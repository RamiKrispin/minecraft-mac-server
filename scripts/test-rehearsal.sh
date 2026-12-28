#!/bin/bash
# The one-Mac rehearsal of a move between two Macs (v0.1.1 steps 4.1 and 4.2,
# AT-14): the real make move-prepare, move-out, move-in, move-abort, move-cancel,
# and world-recover, run against each other. No file of a move is made by hand.
#
# Usage:  scripts/test-rehearsal.sh             everything, about 12 minutes
#         scripts/test-rehearsal.sh --no-boot   without the part that boots servers
#         scripts/test-rehearsal.sh --part <moves|cases|stops|boot|guided>  one part
#
#   moves   there and back, over the network and from a folder; cancelling; broken
#           records; emergency recovery; random commands on both Macs
#   cases   the four AT-14 failure cases, with the checks before and after the retry
#   stops   kill -9 spread over every command of both sides
#   boot    with real servers: a sign, the move, the refusals, a development world
#   guided  with real servers: scripts/test-move-guided.sh, the test that the operator
#           runs on two real Macs, with the answers typed by a script
#
# Two Macs on one: each side has its own copy of the repository, settings, data,
# backup, and LaunchAgents folder, Compose project, and port, and a stand-in for
# the command that identifies a Mac. Stand-ins too: Finder, launchd, and the SSH
# port. Without "boot", the isolated test server is a stand-in that reads the sign
# from a file in the backup. The network copy goes through an SSH server of this
# script, on 127.0.0.1, with a key in place of the password.
#
# After every step the same question is asked: may more than one Mac play? The
# answer must never be yes.
#
# Your server keeps running. Your settings, world, backups, schedule, and Remote
# Login are never changed; the last checks confirm it. Only the line
# MINECRAFT_EULA in your .env is read.
#
# Needs Docker Desktop and the pinned image. Must run on the stock macOS
# /bin/bash 3.2. Results: tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-rh-$$"
RESULT_REL="tmp/test-results/rehearsal-$(date +%Y%m%d-%H%M%S)-$$.txt"
PARTS=" moves cases stops boot guided "
case "$#:${1:-}:${2:-}" in
  0::) ;;
  1:--no-boot:) PARTS=" moves cases stops " ;;
  2:--part:moves | 2:--part:cases | 2:--part:stops | 2:--part:boot | 2:--part:guided)
    PARTS=" $2 "
    RESULT_REL="${RESULT_REL%.txt}-$2.txt"
    ;;
  *) echo "Usage: scripts/test-rehearsal.sh [--no-boot | --part moves|cases|stops|boot|guided]" >&2; exit 2 ;;
esac
RESULT="$ROOT/$RESULT_REL"
runs() { case "$PARTS" in *" $1 "*) return 0 ;; esac; return 1; }

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT BACKUP LABEL SIGN SIGN_TEXT ALLOW_VERSION_CHANGE MAKEFLAGS \
  TO RELEASE DRY_RUN FROM DIE_AT DIE_IN COUNT HOLD SSH_ON

git -C "$ROOT" check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$ROOT/tmp/test-results" || exit 1
# Your real settings folder, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_SETTINGS=$SETTINGS_DIR
REAL_ENV=$SETTINGS_ENV
REAL_AGENT="$HOME/Library/LaunchAgents/local.minecraft-mac-server.backup.plist"
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
# shellcheck source=lib/test-old-releases.sh
. "$ROOT/scripts/lib/test-old-releases.sh" || exit 1
# shellcheck source=lib/test-boot-lock.sh
. "$ROOT/scripts/lib/test-boot-lock.sh" || exit 1
T=$(mktemp -d "$ROOT/tmp/rehearsal.XXXXXX") || exit 1
NET=$(mktemp -d /tmp/mcms-rh-test.XXXXXX) || exit 1     # keys of the test SSH server
export MC_CONFIG_DIR="$T/settings"     # nothing below reads yours
mkdir -p "$MC_CONFIG_DIR"
: >"$RESULT"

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
test_containers() {
  docker ps -a --format '{{.ID}} {{.Names}}' 2>/dev/null | awk -v p="$TEST_PROJECT-" 'index($2, p) == 1 { print $1 }'
}
stop_sshd() { [ ! -f "$NET/pid" ] || kill "$(cat "$NET/pid")" 2>/dev/null; }
cleanup() {
  local id
  trap '' INT TERM
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null
  pkill -f "^/usr/bin/expect $T/" 2>/dev/null
  stop_sshd
  for id in $(test_containers); do docker rm -f "$id" >/dev/null 2>&1; done
  for id in $(docker network ls --format '{{.Name}}' | grep "^$TEST_PROJECT-"); do docker network rm "$id" >/dev/null 2>&1; done
  boot_unlock
  chmod -R u+rwX "$T" 2>/dev/null
  case "$T" in "$ROOT"/tmp/rehearsal.??????) rm -rf "${T:?}" ;; esac
  case "$NET" in /tmp/mcms-rh-test.??????) rm -rf "${NET:?}" ;; esac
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
ssh_port_open() { /usr/bin/nc -z -G 1 127.0.0.1 22 >/dev/null 2>&1 && echo on || echo off; }

{
  printf 'Rehearsal of a move between two Macs, on this Mac, %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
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
SSH_BEFORE=$(ssh_port_open)

# --- Stand-ins --------------------------------------------------------------------

free_port() { # free_port FROM
  local p=$1
  while /usr/bin/nc -z -G 1 127.0.0.1 "$p" >/dev/null 2>&1; do p=$((p + 1)); done
  printf '%s' "$p"
}
# Away from the ports of the other suites, which may run at the same time.
PORT_OLD=$(free_port $((25800 + $$ % 150 * 2)))
PORT_NEW=$(free_port $((PORT_OLD + 1)))
SSH_PORT=$(free_port $((22950 + $$ % 500)))

BIN="$T/bin"
mkdir -p "$BIN" "$T/mac-old" "$T/mac-new" "$T/mac-third"
for m in old new third; do
  printf '#!/bin/bash\necho %s\n' "'  \"IOPlatformUUID\" = \"00000000-$m\"'" >"$T/mac-$m/ioreg"
done
printf '#!/bin/bash\necho rehearsal-mac\n' >"$BIN/scutil"
printf '#!/bin/bash\nexit 0\n' >"$BIN/open"
printf '#!/bin/bash\n[ "${*: -1}" = 22 ] || exec /usr/bin/nc "$@"\n[ -n "${SSH_ON:-}" ]\n' >"$BIN/nc"
cat >"$BIN/launchctl" <<'EOT'
#!/bin/bash
case "$1" in
  print) [ -e "$AGENTS/loaded" ] ;;
  bootout) rm -f "${AGENTS:?}/loaded" ;;
  *) exit 1 ;;
esac
EOT
# The name in FROM= leads to the test SSH server, whatever it is.
printf '#!/bin/bash\nexec /usr/bin/ssh -p %s -i %s/user -o HostName=127.0.0.1 -o HostKeyAlias=rehearsal -o IdentitiesOnly=yes -o PubkeyAuthentication=yes -o PreferredAuthentications=publickey "$@"\n' "$SSH_PORT" "$NET" >"$BIN/ssh"
printf '#!/bin/bash\n/usr/bin/ssh-keyscan -p %s -T 5 -t ed25519 127.0.0.1 2>/dev/null | sed "s/^[^# ]* /rehearsal /"\n' "$SSH_PORT" >"$BIN/ssh-keyscan"
chmod +x "$BIN"/* "$T"/mac-*/ioreg
export PATH="$BIN:$PATH"
PATH_ALL=$PATH
export BACKUP_SCHEDULE_LABEL="local.mcms-test.$$" BACKUP_SCHEDULE_LAUNCHCTL="$BIN/launchctl"

for m in host user; do ssh-keygen -q -t ed25519 -N '' -C test -f "$NET/$m"; done
cat >"$NET/cfg" <<EOT
Port $SSH_PORT
ListenAddress 127.0.0.1
HostKey $NET/host
AuthorizedKeysFile $NET/user.pub
PidFile $NET/pid
UsePAM no
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
Subsystem sftp internal-sftp
ForceCommand internal-sftp
AllowTcpForwarding no
EOT
SSHD=0
if runs moves || runs cases || runs boot || runs guided; then
  /usr/sbin/sshd -f "$NET/cfg" -E "$NET/log" && sleep 1 && /usr/bin/nc -z -G 2 127.0.0.1 "$SSH_PORT" >/dev/null 2>&1 && SSHD=1
fi

# In the copies only: a hook at the start of a script's main function that can kill
# it before command number DIE_AT, or before the first command of the function
# DIE_IN, or write every command's number and function to the file COUNT.
cat >"$T/hook" <<'EOT'
  HOOK_N=0
  if [ -n "${DIE_AT:-}${DIE_IN:-}${COUNT:-}" ]; then
    set -T
    trap 'HOOK_N=$((HOOK_N + 1)); [ "$HOOK_N" != "${DIE_AT:-}" ] || kill -9 $$; [ "${FUNCNAME[0]:-}" != "${DIE_IN:-none}" ] || kill -9 $$; [ -z "${COUNT:-}" ] || printf "%s %s\n" "$HOOK_N" "${FUNCNAME[0]:-}" >>"$COUNT"' DEBUG
  fi
EOT

# --- The two Macs --------------------------------------------------------------------

# on SIDE: from here on, commands run on that Mac (old, new, or third).
on() {
  SIDE=$1
  HERE="$PAIR/$1" WORK="$PAIR/$1/repo" DATA="$PAIR/$1/data" STORE="$PAIR/$1/backups"
  export MC_CONFIG_DIR="$HERE/settings" AGENTS="$HERE/agents" BACKUP_SCHEDULE_AGENTS_DIR="$HERE/agents"
  REC="$MC_CONFIG_DIR/world-state" MOVE="$MC_CONFIG_DIR/move"
  PROJECT="$TEST_PROJECT-$NAME-$1" BS_FILE="$AGENTS/$BACKUP_SCHEDULE_LABEL.plist"
  PORT=$PORT_NEW
  [ "$1" != old ] || PORT=$PORT_OLD
  export PATH="$T/mac-$1:$PATH_ALL"
}

# new_mac SIDE [real]: an empty Mac that is set up: a fresh copy of the repository
# with its settings and folders. "real" keeps the real isolated test server.
new_mac() {
  on "$1"
  mkdir -p "$WORK/config" "$WORK/scripts/lib" "$MC_CONFIG_DIR" "$STORE" "$AGENTS" || exit 1
  cp "$ROOT/Makefile" "$ROOT/.gitignore" "$ROOT/.env.example" "$ROOT/VERSION" "$WORK/" && cp "$ROOT/config/versions.env" "$WORK/config/" &&
    cp "$ROOT"/scripts/*.sh "$WORK/scripts/" && cp "$ROOT"/scripts/lib/*.sh "$WORK/scripts/lib/" || exit 1
  sed "s/^name: .*/name: $PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
  sed "s/published: \"25565\"/published: \"$PORT\"/" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
  sed -i '' 's/\$SRV_BIND:\$SRV_PORT/$SRV_BIND:'"$PORT"'/g' "$WORK/scripts/server.sh"
  sed -i '' 's/\$HC_BIND:\$SRV_PORT "/$HC_BIND:'"$PORT"' "/' "$WORK/scripts/healthcheck.sh"
  sed -i '' "s|^MT_HOST_KEY=.*|MT_HOST_KEY=$NET/host.pub|" "$WORK/scripts/lib/move-transfer.sh"
  sed -i '' "/^mo_main() {\$/r $T/hook" "$WORK/scripts/move-out.sh"
  sed -i '' "/^mi_main() {\$/r $T/hook" "$WORK/scripts/move-in.sh"
  # The real preflight has its own tests, and judges the real Mac.
  cat >"$WORK/scripts/preflight.sh" <<'EOT'
#!/bin/bash
[ "${BASH_SOURCE[0]}" = "$0" ] || { detect_profile_role() { PF_ROLE=development; }; return 0; }
echo "stand-in preflight"
EOT
  if [ "${2:-}" != real ]; then
    # Reads the sign from the backup, as the real one reads it from the world.
    # HOLD makes it wait, so that a move can be stopped while it "runs".
    cat >"$WORK/scripts/restore-test.sh" <<'EOT'
#!/bin/bash
[ -z "${HOLD:-}" ] || { : >"$HOLD"; sleep 30; }
tar -xzOf "$BACKUP" data/world/sign 2>/dev/null | grep -qxF "$SIGN|$SIGN_TEXT" || { echo "  FAIL  Sign: not found"; exit 1; }
echo "stand-in: the backup loads, and the sign is there"
EOT
  fi
  chmod +x "$WORK"/scripts/*.sh
  sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$STORE|" \
    -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=1G|' -e 's|^MINECRAFT_EULA=.*|MINECRAFT_EULA=TRUE|' "$ROOT/.env.example" >"$MC_CONFIG_DIR/.env"
}
# The old Mac runs a small world: a server container, a schedule, a backup.
give_world() {
  mkdir -p "$DATA/world/region"
  printf 'level\n' >"$DATA/world/level.dat"
  printf '5 200 -5|moving day\n' >"$DATA/world/sign"
  head -c 200000 /dev/urandom >"$DATA/world/region/r.0.0.mca"
  printf '[{"uuid":"11111111-1111-1111-1111-111111111111","name":"TestPlayerOne"}]\n' >"$DATA/whitelist.json"
  printf '[{"uuid":"11111111-1111-1111-1111-111111111111","name":"TestPlayerOne","level":4}]\n' >"$DATA/ops.json"
  printf 'online-mode=true\nrcon.password=\n' >"$DATA/server.properties"
  test_record "$WORK" active || exit 1
  was_playing
  WORLD_SUM=$(tree_sum "$DATA")
}
# was_playing: as "make up", "make stop", and "make backup-schedule" leave a Mac.
was_playing() {
  : >"$AGENTS/loaded"
  (cd "$WORK" && . scripts/backup-schedule.sh && write_plist >"$BS_PLIST")
  [ -n "$(containers "$PROJECT")" ] || docker create --label "com.docker.compose.project=$PROJECT" --label com.docker.compose.service=minecraft \
    --name "$PROJECT-minecraft-1" -v "$DATA:/data" "$IMAGE" >/dev/null || exit 1
}
pair() { # pair NAME: an old Mac with a world, and a new one without
  NAME=$1 PAIR="$T/p-$1"
  new_mac new
  new_mac old
  give_world
}
unpair() { # a finished pair takes room and a container
  local s
  for s in old new; do docker rm -f "$TEST_PROJECT-$NAME-$s-minecraft-1" >/dev/null 2>&1; done
  rm -rf "${PAIR:?}"
}

mk() { OUT=$(make --no-print-directory -C "$WORK" "$@" </dev/null 2>&1); RC=$?; }
mk_typed() { # mk_typed WORDS TARGET...
  local words=$1
  shift
  OUT=$(printf '%s\n' "$words" | make --no-print-directory -C "$WORK" "$@" 2>&1)
  RC=$?
}
kill_at() { # kill_at WHERE COMMAND...: in:<function> or at:<number>
  case "$1" in in:*) export DIE_IN=${1#in:} ;; at:*) export DIE_AT=${1#at:} ;; esac
  shift
  "$@"
  unset DIE_IN DIE_AT
}
why() { printf 'exit %s: %s' "$RC" "$(printf '%s\n' "$OUT" | grep -A1 'FAIL' | head -3 | tr '\n' ' ')"; }
says() { printf '%s\n' "$OUT" | grep -Eq -- "$1"; }
expect() { # expect NAME ok|refused PATTERN
  local good=1
  if [ "$2" = ok ]; then [ "$RC" -eq 0 ] || good=0; else [ "$RC" -ne 0 ] || good=0; fi
  [ "$good" -eq 1 ] && says "$3"
  check $? "$1" "$(why)"
}
rec() { sed -n "s/^$2=//p" "$PAIR/$1/settings/world-state" 2>/dev/null | head -1; }

# The commands of a move, on the Mac they belong to.
prepare() { # prepare SIDE [WORDS]
  on "$1"
  mk_typed "${2:-}" move-prepare
  CODE=$(printf '%s\n' "$OUT" | sed -n 's/^Destination code: \([0-9a-f]\{16\}\)$/\1/p')
}
out() { on "${1:-old}"; mk move-out TO="$CODE" SIGN="5 200 -5" SIGN_TEXT="moving day"; }
archive_of() { ls "$PAIR/$1"/settings/move/mcms-*.tar.gz 2>/dev/null | tail -1; }
in_from_folder() { # in_from_folder [SIDE [OTHER]]
  local a
  a=$(archive_of "${2:-old}")
  on "${1:-new}"
  mk move-in BACKUP="$a"
}
in_over_network() { # the very command that move-out printed
  local from
  from=$(printf '%s\n' "$OUT_SAID" | sed -n 's/^  make move-in FROM="\(.*\)"$/\1/p' | head -1)
  on "${1:-new}"
  mk_typed "the fingerprints match" move-in FROM="$from"
}

# --- What must be true ------------------------------------------------------------------

# may_play SIDE: would make up start a world there? Asked with the same function,
# and by looking at the folder.
may_play() {
  (on "$1" && cd "$WORK" 2>/dev/null && . scripts/server.sh && ws_load && ws_allows_play && resolve_config && check_not_shut_away && world_state "$SRV_DATA" && [ "$SRV_STATE" = world ]) >/dev/null 2>&1
}
players() { # which Macs may play now
  local s all=""
  for s in old new third; do [ ! -d "$PAIR/$s" ] || ! may_play "$s" || all="$all$s "; done
  printf '%s' "${all% }"
}
never_both() { case "$(players)" in *' '*) printf 'MORE THAN ONE MAC MAY PLAY: %s; ' "$(players)" ;; esac; }
# world_kept: the world of the move is there, unchanged, as a folder on some Mac.
world_kept() {
  local d
  for d in "$PAIR"/*/data "$PAIR"/*/data.moved-*; do
    [ ! -d "$d/world" ] || [ "$(tree_sum "$d")" != "$WORLD_SUM" ] || return 0
  done
  printf 'the world is nowhere complete; '
}
# refuses SIDE: that Mac starts no world and makes no new one. Prints what does not.
refuses() {
  local before
  on "$1"
  before=$(tree_sum "$DATA")
  mk up
  [ "$RC" -ne 0 ] && says 'may not run the world now' || printf 'make up on the %s Mac: %s; ' "$1" "$(why)"
  mk_typed "new world" data-init
  [ "$RC" -ne 0 ] && says 'may not run the world now' || printf 'make data-init on the %s Mac: %s; ' "$1" "$(why)"
  [ -z "$(containers "$PROJECT")" ] || printf 'a server container on the %s Mac; ' "$1"
  ! /usr/bin/nc -z -G 1 127.0.0.1 "$PORT" >/dev/null 2>&1 || printf 'something listens on the %s Mac; ' "$1"
  [ "$(tree_sum "$DATA")" = "$before" ] || printf 'the data folder of the %s Mac changed; ' "$1"
}
# complete FROM TO: the move is over. Prints what is not as it should be.
complete() {
  local from=$1 to=$2 f
  never_both
  [ "$(players)" = "$to" ] || printf 'may play: %s; ' "$(players)"
  [ "$(rec "$to" world_id)" = "$TEST_WORLD_ID" ] || printf 'another world ID; '
  [ "$(tree_sum "$PAIR/$to/data")" = "$WORLD_SUM" ] || printf 'another world on the %s Mac; ' "$to"
  f=$(ls -d "$PAIR/$from"/data.moved-*-"$CODE" 2>/dev/null)
  [ -n "$f" ] && [ "$(tree_sum "$f")" = "$WORLD_SUM" ] || printf 'the shut-away world of the %s Mac changed; ' "$from"
  [ -z "$(ls -d "$PAIR/$to"/data.incoming-* 2>/dev/null)" ] || printf 'a waiting copy is left; '
  lock_free "$PAIR/$to/settings" && lock_free "$PAIR/$from/settings" || printf 'a lock is still held; '
  is_marker "$PAIR/$from/repo" "$PAIR/$from/data" "$CODE" || printf 'no marker of this move in the place of the data folder of the %s Mac; ' "$from"
  [ ! -e "$PAIR/$from/agents/$BACKUP_SCHEDULE_LABEL.plist" ] || printf 'the %s Mac still has its schedule; ' "$from"
  refuses "$from"
}
is_complete() { local bad; bad=$(complete "$1" "$2"); [ -z "$bad" ]; check $? "$3" "$bad"; }
nobody() { # nobody WHAT: both Macs are blocked, and the world is safe
  local bad
  bad="$(refuses new)$(refuses old)$(world_kept)"
  [ -z "$(players)" ] || bad="${bad}may play: $(players); "
  [ -z "$bad" ]
  check $? "$1" "$bad"
}

# --- 4.1 There and back ------------------------------------------------------------------

there_and_back() {
  local first bad tag
  pair moves
  say "4.1 There and back, three moves in a row"
  prepare new
  expect "New Mac: make move-prepare prints a code" ok '^Destination code'
  first=$CODE
  [ "$(players)" = old ]
  check $? "  the old Mac still runs its world"
  bad=$(refuses new)
  [ -z "$bad" ]
  check $? "  the new Mac refuses to start or make a world" "$bad"
  out
  OUT_SAID=$OUT
  expect "Old Mac: make move-out with that code" ok 'move-out: done'
  nobody "  now nobody can play, and no new world can be made"
  if [ "$SSHD" -eq 1 ]; then
    in_over_network
    expect "New Mac: the command that move-out printed fetches the files and passes all five gates" ok 'move-in: done'
    printf '%s\n' "$OUT" | grep -qF "$(ssh-keygen -lf "$NET/host.pub" | awk '{ print $2 }')" &&
      printf '%s\n' "$OUT_SAID" | grep -qF "$(ssh-keygen -lf "$NET/host.pub" | awk '{ print $2 }')"
    check $? "  both Macs show the same fingerprint"
  else
    skip "The network copy" "The test SSH server could not start."
    in_from_folder
  fi
  is_complete old new "  the world, its players, and its ID are on the new Mac, and only there"
  on new
  mk move-abort
  expect "New Mac: after the move no release file is written" refused 'no release file is written'
  on old
  mk move-cancel
  expect "Old Mac: it cannot take the world back by itself" refused 'the new Mac may already run it'

  # Played on there, then back.
  on new
  was_playing
  printf 'played on the new Mac\n' >>"$DATA/world/level.dat"
  WORLD_SUM=$(tree_sum "$DATA")
  prepare old "the other Mac has the world now"
  expect "Back: the first Mac opens a move to itself" ok '^Destination code'
  [ "$CODE" != "$first" ] && [ "$(players)" = new ]
  check $? "  with another code, and the world stays playable where it is"
  out new
  expect "  the Mac that has the world hands it over" ok 'move-out: done'
  in_from_folder old new
  expect "  the first Mac takes it" ok 'move-in: done'
  is_complete new old "  with what was played on the other Mac, and only there"
  [ -n "$(ls -d "$PAIR"/old/data.moved-*-"$first")" ]
  check $? "  the folder of the first move is still kept, and was not used"

  on old
  was_playing
  first=$CODE
  prepare new "the other Mac has the world now"
  out
  in_from_folder
  expect "And there again" ok 'move-in: done'
  is_complete old new "  complete, with the files of two earlier moves on both Macs"
  [ "$CODE" != "$first" ] || fail "  a new code"

  if old_releases_here "$ROOT"; then
    on old
    first=$(archive_of old)
    for tag in $OLD_RELEASES; do
      bad=$(old_checkout "$ROOT" "$tag" "$PAIR/releases/$tag" "$PROJECT" "$PORT" && old_opens "$PAIR/releases/$tag" "$PROJECT" "$DATA" "$first" && echo ended)
      [ "$bad" = ended ]
      check $? "Old Mac: with the scripts of $tag, which know no record, nothing opens an old copy" "$bad"
    done
    is_complete old new "  the move is as it was"
  else
    skip "Old Mac: the scripts of older releases open nothing" "Not all of these tags are in this clone: $OLD_RELEASES"
  fi

  # The moved world stays closed in a development folder of the old Mac.
  on old
  first=$(archive_of old)
  export MC_CONFIG_DIR="$HERE/dev-settings"
  mkdir -p "$MC_CONFIG_DIR" "$HERE/dev-backups" "$HERE/dev-data/world"
  sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$HERE/dev-data|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$HERE/dev-backups|" "$HERE/settings/.env" >"$MC_CONFIG_DIR/.env"
  printf 'dev\n' >"$HERE/dev-data/world/level.dat"
  test_record "$WORK" active 0123456789abcdef0123456789abcdef
  mk restore BACKUP="$first"
  expect "Old Mac: a development world refuses the backup of the moved world" refused 'another world|other world'
  [ "$(cat "$HERE/dev-data/world/level.dat")" = dev ]
  check $? "  and stays as it was"
  unpair
}

# --- 4.2 Cancelling ---------------------------------------------------------------------------

cancelling() {
  local rel bad
  pair cancel
  say "" && say "4.2 Cancelling"
  prepare new
  kill_at in:mo_remove_container out
  on old
  mk move-cancel
  expect "Old Mac: before the handoff, move-cancel is enough" ok 'move-cancel: done'
  [ "$(players)" = old ] && [ "$(tree_sum "$PAIR/old/data")" = "$WORLD_SUM" ]
  check $? "  it runs its world again, unchanged"
  was_playing
  out
  expect "  and move-out with the same code still works" ok 'move-out: done'
  on old
  mk move-cancel
  expect "After the handoff the old Mac refuses without the release file" refused 'make move-abort'
  nobody "  nobody can play meanwhile"
  # The new Mac got as far as it can without completing.
  kill_at in:mi_gate_complete in_from_folder
  [ "$(rec new state)" = setup-incomplete ] && [ -d "$PAIR/new/data.incoming-$CODE" ]
  check $? "New Mac: every gate but the last passed, then it was stopped"
  on new
  mk move-abort
  expect "  it gives the move up and writes the release file" ok 'move-abort: done'
  rel="$STORE/mcms-$CODE.release"
  nobody "  still nobody can play"
  in_from_folder
  expect "  it refuses that attempt from now on" refused 'may not run the world now'
  on old
  mk move-cancel RELEASE="$rel"
  expect "Old Mac: with that file it takes the world back" ok 'move-cancel: done'
  [ "$(players)" = old ] && [ "$(tree_sum "$PAIR/old/data")" = "$WORLD_SUM" ]
  check $? "  it runs its world again, unchanged, and only it"
  was_playing
  bad=$CODE
  prepare new
  expect "New Mac: a new move starts" ok '^Destination code'
  out
  expect "  old Mac: with the new code" ok 'move-out: done'
  on old
  mk move-cancel RELEASE="$rel"
  expect "  the release file of the first attempt does not cancel the second" refused 'for another move'
  [ "$bad" != "$CODE" ] && in_from_folder
  expect "  new Mac: it completes" ok 'move-in: done'
  is_complete old new "  complete"
  unpair
}

# --- 4.2 Broken records ----------------------------------------------------------------------------

# broken SIDE STATE HOW: the record of that Mac is lost or damaged during a move.
broken() {
  local side=$1 state=$2 how=$3 name bad file
  name="b-$side-$state-$how"
  pair "$name"
  prepare new
  case "$side:$state" in
    old:retired) kill_at in:mo_remove_schedule out ;;
    old:handed-off) out ;;
    new:setup) out; kill_at in:mi_gate_complete in_from_folder ;;
    new:placing) out; kill_at in:mi_place in_from_folder ;;
  esac
  on "$side"
  file=$REC
  bad=$(rec "$side" state)
  case "$state:$bad" in retired:retired | handed-off:handed-off | setup:setup-incomplete | placing:placing) bad="" ;; *) bad="state $bad instead of $state; " ;; esac
  case "$how" in
    missing) rm -f "${file:?}" ;;
    empty) : >"$file" ;;
    cut) head -c 100 "$file" >"$file.x" && mv "$file.x" "$file" ;;
    unreadable) chmod 000 "$file" ;;
    foreign) (on third && MC_CONFIG_DIR="$PAIR/$side/settings" && test_record "$PAIR/$side/repo" active) ;;
  esac
  [ -z "$(players)" ] || bad="${bad}may play: $(players); "
  mk up
  [ "$RC" -ne 0 ] || bad="${bad}make up started; "
  mk_typed "new world" data-init
  [ "$RC" -ne 0 ] || bad="${bad}make data-init made a world; "
  [ -z "$(containers "$PROJECT")" ] || [ "$side" = old ] || bad="${bad}a container; "
  mk world-claim
  [ "$RC" -ne 0 ] || bad="${bad}make world-claim; "
  if [ "$side" = old ]; then mk move-cancel; else in_from_folder; fi
  [ "$RC" -ne 0 ] || bad="${bad}a move command went on; "
  on "$side"
  if [ "$side" = old ]; then out; else mk move-abort; fi
  [ "$RC" -ne 0 ] || bad="${bad}another move command went on; "
  bad="$bad$(never_both)$(world_kept)"
  [ -z "$(players)" ] || bad="${bad}may play afterwards: $(players); "
  # The one way past it, with the typed sentence.
  file=$(archive_of old)
  mk_typed "yes" world-recover BACKUP="$file"
  [ "$RC" -ne 0 ] && [ -z "$(players)" ] || bad="${bad}world-recover without the sentence; "
  mk_typed "the other Mac will never run this world again" world-recover BACKUP="$file"
  [ "$RC" -eq 0 ] && [ "$(players)" = "$side" ] || bad="${bad}world-recover: $(why); "
  [ "$(rec "$side" world_id)" = "$TEST_WORLD_ID" ] || bad="${bad}another world ID; "
  printf '%s' "$bad" >"$T/broken.$name"
  unpair
}

# --- 4.2 Emergency recovery ---------------------------------------------------------------------------

SENTENCE="the other Mac will never run this world again"
recovery() {
  local a sum
  pair recover
  say "" && say "4.2 Emergency recovery"
  mk_typed "$SENTENCE" world-recover
  expect "A Mac that runs its world refuses it" refused 'FAIL'
  mk backup
  a=$(ls "$STORE"/mcms-*.tar.gz | tail -1)
  # The old Mac is lost. A Mac without a record gets its backup.
  on new
  cp "$a" "$a.sha256" "$STORE/"
  a=${a##*/}
  sum=$(tree_sum "$HERE")
  mk_typed "the other mac will never run this world again" world-recover BACKUP="$a"
  expect "Any other sentence is refused" refused 'FAIL|Not confirmed'
  [ "$(tree_sum "$HERE")" = "$sum" ]
  check $? "  and changes nothing"
  rm -rf "${PAIR:?}/old.lost" && mv "$PAIR/old" "$PAIR/old.lost"
  mk_typed "$SENTENCE" world-recover BACKUP="$a"
  expect "The old Mac is lost: a Mac with no record restores its backup" ok 'world-recover: done'
  [ "$(players)" = new ] && [ "$(rec new world_id)" = "$TEST_WORLD_ID" ] && [ "$(tree_sum "$DATA/world")" = "$(tree_sum "$PAIR/old.lost/data/world")" ]
  check $? "  with the same world and world ID"
  mk move-status
  expect "  make move-status keeps showing it" ok 'WARN .*recover'
  # Its record is damaged later: the backups of before stay usable.
  was_playing
  WORLD_SUM=$(tree_sum "$DATA")
  mk backup
  a=$(ls "$STORE"/mcms-*.tar.gz | tail -1)
  docker rm "$PROJECT-minecraft-1" >/dev/null
  printf 'state=active\n' >"$REC"
  mk_typed "$SENTENCE" world-recover
  expect "A damaged record is repaired" ok 'world-recover: done'
  [ "$(rec new world_id)" = "$TEST_WORLD_ID" ] && [ "$(tree_sum "$DATA")" = "$WORLD_SUM" ]
  check $? "  with the same world ID, and the world untouched"
  mk restore BACKUP="$a"
  expect "  a backup from before can still be restored" ok 'restore: done|restored'
  # A recovered Mac can move its world on.
  docker rm "$PROJECT-minecraft-1" >/dev/null 2>&1
  WORLD_SUM=$(tree_sum "$DATA")
  new_mac old
  prepare old
  out new
  expect "A recovered Mac can hand its world over as usual" ok 'move-out: done'
  in_from_folder old new
  expect "  and the next Mac takes it" ok 'move-in: done'
  is_complete new old "  complete, and the recovery is no longer shown"
  unpair

  pair lostnew
  prepare new
  out
  mv "$PAIR/new" "$PAIR/new.lost"
  on old
  mk_typed "$SENTENCE" world-recover BACKUP="$(archive_of old)"
  expect "The new Mac is lost after the handoff: the old Mac restores the backup it handed over" ok 'world-recover: done'
  [ "$(players)" = old ] && [ "$(tree_sum "$DATA/world")" = "$(tree_sum "$(ls -d "$DATA".moved-*)/world")" ]
  check $? "  with that world, and the shut-away folder unused"
  was_playing
  WORLD_SUM=$(tree_sum "$DATA")
  new_mac new
  a=$CODE
  prepare new
  out
  expect "  a new move to a replacement Mac works" ok 'move-out: done'
  [ "$(ls "$MOVE"/*.handoff | wc -l | tr -d ' ')" -ge 1 ] && [ "$a" != "$CODE" ]
  in_from_folder
  expect "  and completes" ok 'move-in: done'
  is_complete old new "  complete"
  unpair

  pair placing
  prepare new
  out
  kill_at in:mi_place in_from_folder
  mk_typed "$SENTENCE" world-recover BACKUP="$(archive_of old)"
  expect "At the last step of a move it refuses and names make move-in" refused 'make move-in'
  [ "$(rec new state)" = placing ]
  check $? "  and changes nothing"
  in_from_folder
  is_complete old new "  the same make move-in finishes"
  unpair
}

# --- 4.2 Random commands ---------------------------------------------------------------------------------

# roam SEED: thirty commands on both Macs. Two of three are the next step of a move
# or of cancelling it, the others are random, also where they make no sense. A
# third of all is killed at a random point. Whatever happens, never two Macs that
# may play, and the world is never lost. world-recover is left out: there the
# operator's own sentence decides.
roam() {
  local seed=$1 i=0 side other bad="" did="" where rel max=30 holder=old moves=0 now do
  RANDOM=$seed
  pair "roam$seed"
  while [ "$i" -lt "$max" ] && [ -z "$bad" ]; do
    i=$((i + 1))
    side=$holder other=new
    [ "$holder" = old ] || other=old
    case $((RANDOM % 3)):$(rec "$side" state):$(rec "$other" state) in
      0:*)
        [ $((RANDOM % 2)) -eq 0 ] || { now=$side side=$other other=$now; }
        do=$((RANDOM % 6))
        ;;
      *:handed-off:setup-incomplete | *:handed-off:placing) now=$side side=$other other=$now do=3 ;;
      *:handed-off:aborted | *:retired:aborted) do=5 ;;
      *:setup-incomplete)
        # A code from before the last cancel is still open on the first Mac.
        do=2
        case "$(rec "$side" attempt)" in none | "$(rec "$other" attempt)") ;; *) do=5 ;; esac
        ;;
      *) now=$side side=$other other=$now do=0 ;;
    esac
    where=""
    [ $((RANDOM % 3)) -ne 0 ] || where="at:$((RANDOM % 1500 + 100))"
    on "$side"
    # The codes and files that are really there.
    CODE=$(rec "$other" attempt)
    case "${CODE:-none}" in none) CODE=$(rec "$side" attempt) ;; esac
    # Two of three times the right release file, if there is one, else any.
    rel="$PAIR/$other/backups/mcms-$(rec "$side" attempt).release"
    [ -e "$rel" ] && [ $((RANDOM % 3)) -ne 0 ] || rel=$(ls -t "$PAIR/$other"/backups/*.release 2>/dev/null | sed -n "$((RANDOM % 2 + 1))p")
    case "$do" in
      0)
        did="$did $side:prepare$where"
        # Closing the only world, or saying that the other Mac has it when it does
        # not, leaves nobody who can play: then only world-recover helps. Seeds
        # above 17 do the second one too.
        case "$(rec "$side" state):$(rec "$other" state)" in
          active:*) continue ;;
          handed-off:active) ;;
          handed-off:*) [ "$seed" -gt 17 ] || continue ;;
        esac
        kill_at "$where" mk_typed "the other Mac has the world now" move-prepare
        ;;
      1) did="$did $side:status" && mk move-status ;;
      2) did="$did $side:out$where" && kill_at "$where" out "$side" ;;
      3) did="$did $side:in$where" && kill_at "$where" in_from_folder "$side" "$other" ;;
      4) did="$did $side:abort$where" && kill_at "$where" mk move-abort ;;
      5) did="$did $side:cancel$where" && kill_at "$where" mk move-cancel ${rel:+RELEASE="$rel"} ;;
    esac
    did="$did($RC)"
    bad="$(never_both)$(world_kept)"
    now=$(players)
    case "$now" in "$holder" | '') ;; *) moves=$((moves + 1)) holder=$now ;; esac
  done
  printf '%s|%s' "$bad" "$did" >"$T/roam.$seed"
  printf '%s commands, the world changed Macs %s times' "$i" "$moves" >"$T/roam.$seed.n"
  [ -z "${ROAM_LOG:-}" ] || printf '%s\n' "$did" >"$ROAM_LOG.$seed"
  unpair
}

# --- 4.2 The four failure cases of AT-14 -----------------------------------------------------------------------

# before_retry [WHAT killed]: what AT-14 asks for after a failure, before the retry.
before_retry() {
  local bad f a
  bad="$(refuses new)$(refuses old)"
  [ -z "$bad" ]
  check $? "  before the retry: no server, no port, no new world, on either Mac" "$bad"
  on new
  [ ! -e "$DATA" ] && [ "$(rec new state)" != active ]
  check $? "  before the retry: no world in the data folder of the new Mac"
  a=$(archive_of old)
  f=$(ls -d "$PAIR"/old/data.moved-*)
  (cd "$PAIR/old/settings/move" && shasum -a 256 -c "${a##*/}.sha256" --status) && [ "$(shasum -a 256 <"$a")" = "$SOURCE_SUM" ] &&
    [ "$(tree_sum "$f")" = "$WORLD_SUM" ]
  check $? "  before the retry: the source backup and the old Mac's folder are unchanged"
  [ "${2:-}" = killed ] || { printf '%s\n' "$SAID" | grep -q 'STOPPED at "' && printf '%s\n' "$SAID" | grep -q "run the same 'make move-in' command again"; }
  check $? "  the message names the step and the retry"
  on new
  mk move-status
  says 'make move-in'
  check $? "  make move-status names the retry as well"
}
after_retry() {
  expect "  the retry completes the move" ok 'move-in: done'
  is_complete old new "  after the retry: only the new Mac can serve the world"
  unpair
}
handed_over() { # handed_over NAME: up to the moment the new Mac brings the files
  pair "$1"
  prepare new
  out
  OUT_SAID=$OUT
  SOURCE_SUM=$(shasum -a 256 <"$(archive_of old)")
}
# wait_then_kill WHAT: runs move-in from a folder, and kills it, and everything it
# started, as soon as WHAT is there.
wait_then_kill() {
  local a n=0 p
  a=$(archive_of old)
  on new
  make --no-print-directory -C "$WORK" move-in BACKUP="$a" </dev/null >"$HERE/killed.log" 2>&1 &
  while [ "$n" -lt 600 ] && [ ! -e "$1" ]; do sleep 0.1; n=$((n + 1)); done
  p=$(cat "$MC_CONFIG_DIR/.world-lock" 2>/dev/null)
  # shellcheck disable=SC2046
  [ -z "$p" ] || kill -9 "$p" $(pgrep -P "$p") 2>/dev/null
  wait $! 2>/dev/null
  [ -e "$1" ]
}

case_1() {
  local d
  say "" && say "AT-14 case 1: the backup copy is interrupted halfway"
  handed_over case1a
  # A copy that takes its time, so that it can be killed in the middle.
  on new
  sed -i '' 's|^  if ! cp "\$MI_SOURCE/\$1" "\$2" 2>/dev/null; then|  head -c 60000 "$MI_SOURCE/$1" >"$2"; : >"$MC_CONFIG_DIR/../half"; sleep 20\
&|' "$WORK/scripts/move-in.sh"
  grep -q 'sleep 20' "$WORK/scripts/move-in.sh" || fail "  (the slow copy is in place)"
  wait_then_kill "$HERE/half" && [ -n "$(ls "$STORE" | grep 'partial$')" ]
  check $? "Killed while it copies: only a .partial file is there"
  before_retry "" killed
  on new
  cp "$ROOT/scripts/move-in.sh" "$WORK/scripts/move-in.sh"
  in_from_folder
  [ -z "$(ls "$STORE" | grep partial)" ]
  check $? "  the cut-off copy is gone after the retry"
  after_retry

  handed_over case1b
  d="$PAIR/usb" && mkdir "$d" && cp "$(archive_of old)"* "$d/"
  head -c 70000 "$(archive_of old)" >"$d/$(basename "$(archive_of old)")"
  on new
  mk move-in BACKUP="$d/$(basename "$(archive_of old)")"
  SAID=$OUT
  expect "A cut-off file on a drive is refused" refused 'does not match the handoff file'
  before_retry
  in_from_folder
  after_retry

  if [ "$SSHD" -eq 1 ]; then
    handed_over case1c
    # Remote Login goes off after the sign-in, before the backup is copied.
    on new
    sed -i '' 's|^  mi_scp "\$1" "\$2" && return 0|  ssh "${MI_OPTS[@]}" -O exit "$MI_TARGET" >/dev/null 2>\&1\
&|' "$WORK/scripts/move-in.sh"
    grep -q 'O exit "$MI_TARGET" >/dev/null 2>&1$' "$WORK/scripts/move-in.sh" || fail "  (the connection is cut)"
    in_over_network
    SAID=$OUT
    expect "The connection is lost during the copy" refused 'connection to the old Mac was lost'
    before_retry
    on new
    cp "$ROOT/scripts/move-in.sh" "$WORK/scripts/move-in.sh"
    in_over_network
    after_retry

    handed_over case1d
    in_from_folder_after_network
  else
    skip "AT-14 case 1 over the network" "The test SSH server could not start."
  fi
}
# An old Mac that does not answer, and then the other way to bring the files.
in_from_folder_after_network() {
  on new
  mk_typed "the fingerprints match" move-in FROM="nobody@rehearsal-mac.local:nowhere"
  SAID=$OUT
  expect "The network copy does not work at all" refused 'FAIL'
  before_retry
  in_from_folder
  expect "  the other way to bring the files completes the move" ok 'move-in: done'
  is_complete old new "  after the retry: only the new Mac can serve the world"
  unpair
}

case_2() {
  local how d a
  say "" && say "AT-14 case 2: the backup is corrupted"
  for how in "one changed byte" "one changed byte, with a checksum file made for it"; do
    handed_over "case2${#how}"
    a=$(basename "$(archive_of old)")
    d="$PAIR/usb" && mkdir "$d" && cp "$(archive_of old)"* "$d/"
    perl -0777 -i -pe 'substr($_, 5000, 1) ^= "\x01"' "$d/$a"
    [ "$how" = "one changed byte" ] || (cd "$d" && shasum -a 256 "$a" >"$a.sha256")
    on new
    mk move-in BACKUP="$d/$a"
    SAID=$OUT
    expect "A copy with $how is refused" refused 'does not match the handoff file'
    before_retry
    in_from_folder
    after_retry
  done
  handed_over case2c
  kill_at in:mi_gate_backup in_from_folder
  perl -0777 -i -pe 'substr($_, 5000, 1) ^= "\x01"' "$STORE/$(basename "$(archive_of old)")"
  mk move-in
  SAID=$OUT
  expect "A copy that is damaged after it arrived is refused" refused 'or are damaged'
  before_retry
  in_from_folder
  after_retry
}

case_3() {
  say "" && say "AT-14 case 3: the restore is interrupted"
  handed_over case3a
  kill_at in:unpack_backup in_from_folder
  [ "$RC" -ne 0 ] && [ -d "$PAIR/new/data.incoming-$CODE" ]
  check $? "Killed while unpacking: an unfinished copy waits under another name"
  before_retry "" killed
  in_from_folder
  after_retry

  handed_over case3b
  export HOLD="$PAIR/holding"
  wait_then_kill "$HOLD"
  check $? "Killed while the isolated server runs"
  unset HOLD
  before_retry "" killed
  on new
  mk move-in
  after_retry
}

case_4() {
  local f a
  say "" && say "AT-14 case 4: the new Mac restarts after verification, before activation"
  handed_over case4
  kill_at in:mi_gate_complete in_from_folder
  [ "$RC" -ne 0 ] && [ -d "$PAIR/new/data.incoming-$CODE" ] && [ "$(rec new step)" = complete ]
  check $? "Stopped when every check has passed and nothing is recorded yet"
  # A restart ends every process, and with it the lock.
  lock_free "$PAIR/new/settings"
  check $? "  as after a restart, only files are left, and no lock"
  before_retry "" killed
  on new
  mk move-in
  after_retry

  # The same, once play is about to open.
  handed_over case4b
  kill_at in:mi_place in_from_folder
  [ "$(rec new state)" = placing ]
  check $? "Stopped right after the move is recorded as complete"
  before_retry "" killed
  on new
  mk move-abort
  expect "  it can no longer be given up" refused 'can no longer be given up'
  mk move-in
  after_retry
}

# --- 4.2 Killed at every step of both sides ---------------------------------------------------------------------

# killed NAME WHAT WHERE: WHAT is out, in, abort, or cancel. Kills that command,
# asks what must be true on both Macs, tries everything that could go wrong, then
# finishes.
killed() {
  local name=$1 what=$2 where=$3 bad="" states rel=""
  pair "$name"
  prepare new
  case "$what" in
    out) kill_at "$where" out ;;
    in)
      out
      kill_at "$where" in_from_folder
      ;;
    abort | cancel)
      out
      kill_at in:mi_gate_complete in_from_folder
      if [ "$what" = abort ]; then kill_at "$where" mk move-abort; else
        mk move-abort
        rel="$STORE/mcms-$CODE.release"
        on old
        kill_at "$where" mk move-cancel RELEASE="$rel"
      fi
      ;;
  esac
  # move-out looks at every container on this Mac, so with fewer of them than at the
  # count it has fewer commands, and the last number may be past its end.
  if [ "$RC" -eq 0 ] && [ "${where#at:}" != "$where" ] && [ "${4:-0}" -lt 5 ]; then
    unpair
    killed "$name" "$what" "at:$((${where#at:} - 40))" "$((${4:-0} + 1))"
    return
  fi
  [ "$RC" -ne 0 ] || bad="it was not killed; "
  states="$(rec old state), $(rec new state)"
  bad="$bad$(never_both)$(world_kept)"
  case "$what" in
    out)
      # The new Mac tries with whatever files are there.
      if [ -n "$(archive_of old)" ] && [ "$(rec old state)" != handed-off ]; then
        in_from_folder
        [ "$RC" -ne 0 ] || bad="${bad}move-in went on without the handoff; "
      fi
      bad="$bad$(never_both)"
      out
      [ "$RC" -eq 0 ] || bad="${bad}move-out again: $(why); "
      in_from_folder
      [ "$RC" -eq 0 ] || bad="${bad}move-in: $(why); "
      bad="$bad$(complete old new)"
      ;;
    in)
      # The old Mac tries to take the world back.
      on old
      mk move-cancel
      [ "$RC" -ne 0 ] || bad="${bad}move-cancel went on; "
      [ "$(rec new state)" = active ] || bad="$bad$(refuses new)"
      in_from_folder
      [ "$RC" -eq 0 ] || bad="${bad}move-in again: $(why); "
      bad="$bad$(complete old new)"
      ;;
    *)
      rel="$PAIR/new/backups/mcms-$CODE.release"
      if [ -e "$rel" ]; then
        # Once a release file exists, the new Mac never completes this attempt.
        in_from_folder
        [ "$RC" -ne 0 ] || bad="${bad}move-in went on after the release; "
      fi
      on new
      mk move-abort
      [ "$RC" -eq 0 ] || bad="${bad}move-abort again: $(why); "
      on old
      mk move-cancel RELEASE="$rel"
      [ "$RC" -eq 0 ] || bad="${bad}move-cancel: $(why); "
      [ "$(players)" = old ] && [ "$(tree_sum "$PAIR/old/data")" = "$WORLD_SUM" ] || bad="${bad}the old Mac does not have its world back; "
      in_from_folder
      [ "$RC" -ne 0 ] || bad="${bad}the new Mac went on after the cancel; "
      bad="$bad$(never_both)"
      ;;
  esac
  printf '%s|%s|%s|%s\n' "$what" "$where" "$states" "$bad" >"$T/kill.$name"
  unpair
}

# The numbers of the commands of an undisturbed run of each.
counts() {
  pair count
  prepare new
  COUNT="$T/count.out" out
  COUNT="$T/count.in" kill_at "" in_from_folder
  unpair
  pair count2
  prepare new
  out
  kill_at in:mi_gate_complete in_from_folder
  on new
  COUNT="$T/count.abort" mk move-abort
  on old
  COUNT="$T/count.cancel" mk move-cancel RELEASE="$PAIR/new/backups/mcms-$CODE.release"
  unpair
}
spread() { # spread FILE POINTS: evenly, from the first change of the record on
  local first last i
  first=$(awk '$2 == "ws_update" { print $1; exit }' "$1" 2>/dev/null)
  last=$(tail -1 "$1" 2>/dev/null | cut -d' ' -f1)
  [ "${first:-0}" -gt 0 ] && [ "${last:-0}" -gt "$first" ] || return 1
  # The last commands only clean up, after everything is done.
  last=$((last - 15))
  for i in $(seq 0 $(($2 - 1))); do printf 'at:%s ' "$((first + (last - first) * i / ($2 - 1)))"; done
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
rcon() { docker exec "$PROJECT-minecraft-1" rcon-cli "$@" 2>&1; }
sign_there() { # sign_there WORDS: read in the running server
  rcon 'forceload add 5 -5' >/dev/null
  sleep 3
  rcon 'data get block 5 200 -5 front_text.messages' | grep -q "$1"
}
# The versions of the running server, read as make up reads them.
versions_of() {
  (cd "$WORK" && . scripts/server.sh && id="$PROJECT-minecraft-1" &&
    read_running_versions "$id" "$(docker inspect -f '{{.State.StartedAt}}' "$id")" && printf '%s, Paper %s, Java %s' "$RUN_MINECRAFT" "$RUN_PAPER" "$RUN_JAVA") 2>/dev/null
}
# What differs between two data folders in the world and the player files. A backup
# leaves out what the server makes again: programs, caches, logs, the session lock,
# and the values of three secret settings. Those are written down here, not read from
# the scripts: if a backup ever blanks another setting, this check has to notice.
world_diff() {
  local secret='rcon\.password|management-server-secret|management-server-tls-keystore-password'
  diff -rq -x session.lock "$1/world" "$2/world"
  cmp "$1/whitelist.json" "$2/whitelist.json"
  cmp "$1/ops.json" "$2/ops.json"
  # Names of settings only: a value could be a password.
  diff <(grep -vE "^($secret)=" "$1/server.properties") <(grep -vE "^($secret)=" "$2/server.properties") |
    sed -n 's/^[<>] \([^=]*\).*/server.properties differs: \1/p' | sort -u
}
boot_group() {
  local id moved bad v
  NAME=boot PAIR="$T/p-boot"
  say "" && say "With real servers"
  new_mac new real
  new_mac old real
  mk_typed "new world" data-init
  expect "Old Mac: a world is made" ok 'data-init: done'
  [ "$RC" -eq 0 ] || return
  mk up
  expect "  and started" ok '^ready: '
  rcon 'forceload add 5 -5' >/dev/null
  rcon 'setblock 5 200 -5 minecraft:oak_sign{front_text:{messages:["moving day","","",""]}}' >/dev/null
  v=$(versions_of)
  id=$(rec old world_id)
  prepare new
  expect "New Mac: make move-prepare" ok '^Destination code'
  out
  OUT_SAID=$OUT
  expect "Old Mac: make move-out stops the running server, reads the sign, and hands over" ok 'move-out: done'
  moved=$(ls -d "$DATA".moved-*)
  WORLD_SUM=$(tree_sum "$moved")
  nobody "  nobody can play"
  # Case 3 again, with the real isolated server.
  on new
  make --no-print-directory -C "$WORK" move-in BACKUP="$(archive_of old)" </dev/null >"$HERE/killed.log" 2>&1 &
  bad=0
  while [ "$bad" -lt 180 ] && ! grep -q 'Waiting until the world is loaded' "$HERE/killed.log"; do sleep 1; bad=$((bad + 1)); done
  bad=$(cat "$MC_CONFIG_DIR/.world-lock" 2>/dev/null)
  # shellcheck disable=SC2046
  [ -n "$bad" ] && kill -9 $(pgrep -P "$bad") "$bad" 2>/dev/null
  wait $! 2>/dev/null
  [ -n "$(docker ps -q --filter 'name=^mcms-restore-')" ]
  check $? "New Mac: killed while the isolated server runs"
  nobody "  still nobody can play"
  if [ "$SSHD" -eq 1 ]; then in_over_network; else mk move-in; fi
  expect "  the retry, with the command that move-out printed, completes the move" ok 'move-in: done'
  says 'PASS  Sign at 5 200 -5 .*moving day'
  check $? "  the sign was read in the isolated server"
  bad=$(world_diff "$moved" "$DATA" 2>&1 | head -5)
  [ -z "$bad" ] && [ "$(rec new world_id)" = "$id" ] && [ "$(players)" = new ]
  check $? "  the same world, file by file, with the same ID, and only here" "$bad"
  mk up
  expect "  make up starts it" ok '^ready: '
  sign_there 'moving day'
  check $? "  the sign is there"
  case "$v" in "" | *unknown*) false ;; *) [ "$(versions_of)" = "$v" ] ;; esac
  check $? "  the same versions as on the old Mac ($v)"
  bad=$(refuses old)
  [ -z "$bad" ] && [ "$(tree_sum "$moved")" = "$WORLD_SUM" ]
  check $? "Old Mac: it refuses while the new one plays, and its folder is unchanged" "$bad"
  on new
  mk backup LABEL=pre-move
  expect "New Mac: a backup of the running world" ok '^saved: '
  mk stop

  # Old Mac: a development world, next to the moved one.
  on old
  id=$(archive_of old)
  export MC_CONFIG_DIR="$HERE/dev-settings"
  mkdir -p "$MC_CONFIG_DIR" "$HERE/dev-backups"
  sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$HERE/dev-data|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$HERE/dev-backups|" "$HERE/settings/.env" >"$MC_CONFIG_DIR/.env"
  mk_typed "new world" data-init
  expect "Old Mac: a development world is made with its own settings folder" ok 'data-init: done'
  mk restore BACKUP="$id"
  expect "  it refuses the backup of the moved world" refused 'another world|other world'
  mk up
  expect "  it starts" ok '^ready: '
  ! sign_there 'moving day'
  check $? "  it is another world: the sign is not there"
  mk stop
  on old
  [ "$(rec old state)" = handed-off ] && [ "$(tree_sum "$moved")" = "$WORLD_SUM" ]
  check $? "  the moved world stays retired and unchanged"
}

# --- The guided test, with typed answers ---------------------------------------------------------------------------

# type_answers PART LOG: runs scripts/test-move-guided.sh on this Mac as the operator
# would, and types the answers. ANSWERS_STOP names a question to answer with q.
# PROGRAM and the values it types come from the environment.
write_typist() {
  cat >"$T/typist" <<'EOT'
set timeout 900
log_user 0
log_file -a $env(TYPIST_LOG)
set stop $env(ANSWERS_STOP)
proc answer {what text} {
  global stop
  if {$stop ne "" && [string match "*$stop*" $what]} { set text "q" }
  after 300
  send -- "$text\r"
}
spawn -noecho ./scripts/test-move-guided.sh $env(TYPIST_PART)
expect {
  -re {The code:} { answer "code" $env(CODE); exp_continue }
  -re {The three numbers[^:]*:} { answer "sign" $env(TYPED_SIGN); exp_continue }
  -re {Words that are on the sign:} { answer "words" "moving day"; exp_continue }
  -re {Type "move my world"[^:]*:} { answer "give up" $env(TYPED_GIVE_UP); exp_continue }
  -re {Type "([A-Za-z ]+)" and press Return to go on:} { answer "typed" $expect_out(1,string); exp_continue }
  -re {Type or paste what is between the quotes[^:]*:} { answer "from" $env(TYPED_FROM); exp_continue }
  -re {When the old Mac is finished[^:]*: *Press Return[^:]*:} { answer "old Mac" ""; exp_continue }
  -re {When it is on: *Press Return[^:]*:} { answer "login on" ""; exp_continue }
  -re {When you are in the game: *Press Return[^:]*:} { answer "game" ""; exp_continue }
  -re {type k to keep it on:} { answer "keep on" "k"; exp_continue }
  -re {Press Return, or q[^:]*:} { answer "return" ""; exp_continue }
  -re {\[y/n\]} { answer "yes" "y"; exp_continue }
  timeout { send "\003"; puts "TYPIST: no question in 15 minutes"; exit 97 }
  eof
}
set result [wait]
exit [lindex $result 3]
EOT
}
guided() { # guided SIDE PART [QUESTION-TO-STOP-AT]
  on "$1"
  export TYPIST_PART=$2 ANSWERS_STOP=${3:-} TYPIST_LOG="$PAIR/guided-$2.log" CODE
  : >"$TYPIST_LOG"
  (cd "$WORK" && /usr/bin/expect "$T/typist" </dev/null) >/dev/null 2>&1
  RC=$?
  OUT=$(tr -d '\r' <"$TYPIST_LOG")
  cat "$TYPIST_LOG" >>"$T/guided-$2.all"
}
guided_ok() { # guided_ok NAME PASS|INCOMPLETE [PATTERN]: its result (FAIL if a check failed)
  # The FAIL lines of the make commands are on the screen as well, so they say nothing.
  says "^Result: $2" && says "${3:-.}"
  check $? "$1" "exit $RC: $(printf '%s\n' "$OUT" | grep -A1 -E '^  (FAIL|SKIP)|TYPIST|^Result' | head -8 | tr -s ' ' | tr '\n' ' ')"
}
# A stand-in for what only the operator can do: Remote Login, a restart, the game.
write_guided_stand_ins() {
  local docker
  docker=$(command -v docker)
  export SWITCHES="$T/switches"
  mkdir -p "$SWITCHES"
  cat >"$BIN/docker" <<EOT
#!/bin/bash
if [ "\$1" = logs ] && [ -e "$SWITCHES/joined" ]; then
  echo '[12:00:00 INFO]: TestPlayerOne joined the game'
  exit 0
fi
exec "$docker" "\$@"
EOT
  cat >"$BIN/sysctl" <<EOT
#!/bin/bash
if [ "\$*" = "-n kern.boottime" ] && [ -e "$SWITCHES/restarted" ]; then echo '{ sec = 1, usec = 0 } now'; exit 0; fi
exec /usr/sbin/sysctl "\$@"
EOT
  mv "$BIN/ssh" "$BIN/ssh-on" && mv "$BIN/ssh-keyscan" "$BIN/ssh-keyscan-on"
  printf '#!/bin/bash\n[ -e "%s/login" ] || exit 1\nexec "%s/ssh-keyscan-on" "$@"\n' "$SWITCHES" "$BIN" >"$BIN/ssh-keyscan"
  # A wrong password looks the same to the scripts as a wrong key.
  printf '#!/bin/bash\n[ ! -e "%s/wrong" ] || exec /usr/bin/ssh -p %s -o HostName=127.0.0.1 -o HostKeyAlias=rehearsal -o IdentitiesOnly=yes -o IdentityFile=%s/host -o PreferredAuthentications=publickey "$@"\nexec "%s/ssh-on" "$@"\n' \
    "$SWITCHES" "$SSH_PORT" "$NET" "$BIN" >"$BIN/ssh"
  # A copy over Wi-Fi is slower than one on this Mac.
  printf '#!/bin/bash\nexec /usr/bin/scp -l 40000 "$@"\n' >"$BIN/scp"
  chmod +x "$BIN"/*
}
guided_group() {
  local id moved
  NAME=guided PAIR="$T/p-guided"
  say "" && say "4.3 The guided test, with the answers typed by a script"
  if [ "$SSHD" -ne 1 ]; then skip "The guided test" "The test SSH server could not start."; return; fi
  write_typist
  write_guided_stand_ins
  export TYPED_SIGN="5 200 -5" TYPED_GIVE_UP="move my world" TYPED_FROM="" AT14_DEV_FOLDER="$PAIR/dev"
  new_mac new real
  new_mac old real
  CODE=none
  mk_typed "new world" data-init
  mk up
  expect "Old Mac: a world with a sign" ok '^ready: '
  [ "$RC" -eq 0 ] || return
  rcon 'forceload add 5 -5' >/dev/null
  rcon 'setblock 5 200 -5 minecraft:oak_sign{front_text:{messages:["moving day","","",""]}}' >/dev/null
  # As an installation from before 0.1.1: a world, and no record.
  rm -f "${REC:?}"

  guided old new
  says 'No world was found\|This Mac has no world yet' || says '^  FAIL  This Mac has no world yet'
  check $? "The part for the new Mac refuses on the Mac that has the world"
  [ ! -e "$REC" ] && [ -n "$(docker ps -q --filter "name=^$PROJECT-")" ]
  check $? "  and changes nothing there"

  guided new new "old Mac"
  guided_ok "New Mac: it opens the move, shows the code, and can be stopped" INCOMPLETE 'The code for it:'
  CODE=$(rec new attempt)
  guided old old "give up"
  guided_ok "Old Mac: stopped at the last question, after the backup and the dry run" INCOMPLETE 'Dry run: nothing was changed'
  [ "$(rec old state)" = active ] && [ -n "$(docker ps -q --filter "name=^$PROJECT-")" ] && [ -f "$DATA/world/level.dat" ]
  check $? "  the world is still there, and its server still runs"
  TYPED_GIVE_UP="yes" guided old old
  guided_ok "Old Mac: any other answer than the sentence gives nothing up" INCOMPLETE 'Nothing was given up'
  [ "$(rec old state)" = active ] && [ -n "$(docker ps -q --filter "name=^$PROJECT-")" ]
  check $? "  the server still runs"
  TYPED_SIGN="6 200 -5" guided old old
  says '^  FAIL  make move-out finishes' && [ "$(rec old state)" = active ] && [ -f "$DATA/world/level.dat" ]
  check $? "Old Mac: with a position where no sign is, nothing is given up" "$(why)"
  guided old old
  guided_ok "Old Mac: with the right answers the whole part passes" PASS 'the backup is proven'
  [ "$(rec old state)" = handed-off ]
  check $? "  the world is handed over"
  moved=$(ls -d "$DATA".moved-*)
  WORLD_SUM=$(tree_sum "$moved")
  TYPED_FROM=$(printf '%s\n' "$OUT" | sed -n 's/^ *make move-in FROM="\(.*\)"$/\1/p' | head -1)
  [ -n "$TYPED_FROM" ]
  check $? "  it shows the command for the new Mac"
  guided old old
  guided_ok "Old Mac: a second run only checks" PASS
  says '^  \$ make move-out' && check 1 "  it does not run make move-out again" || check 0 "  it does not run make move-out again"

  guided new new "login on"
  guided_ok "New Mac: with Remote Login off, the first failure" INCOMPLETE 'PASS  Unreachable: make move-in stops'
  : >"$SWITCHES/login" && : >"$SWITCHES/wrong"
  # The wrong key counts for this step only.
  guided new new "from"
  (while ! grep -q 'Case 1: the copy is interrupted' "$PAIR/guided-new.log" 2>/dev/null; do sleep 0.2; done; rm -f "$SWITCHES/wrong") &
  guided new new
  guided_ok "New Mac: every failure on purpose, then the planned stop for the restart" INCOMPLETE 'Please restart this Mac now'
  says 'PASS  Wrong password: make move-in stops' && says 'PASS  Case 1: the copy was stopped halfway'
  check $? "  a wrong password, and a copy stopped halfway"
  says 'PASS  Case 2: a copy with one changed byte is refused' && says "PASS  Case 2: a checksum file made for the damaged copy does not help"
  check $? "  a damaged copy, also with a checksum file of its own"
  says 'PASS  Case 3: stopped while unpacking' && says 'PASS  Case 3: stopped while the isolated test server ran'
  check $? "  a restore stopped twice"
  says 'PASS  Case 4: every check passed, and the last step was not reached' && [ "$(rec new state)" = setup-incomplete ]
  check $? "  every check passed, and the last step waits"
  guided new new
  guided_ok "New Mac: without a restart it asks for it again" INCOMPLETE 'Please restart this Mac now'
  : >"$SWITCHES/restarted"
  guided new new
  guided_ok "New Mac: after the restart the move completes, and nobody has joined yet" INCOMPLETE 'SKIP  AT-15: your account joins'
  [ "$(rec new state)" = active ] && [ "$(players)" = new ]
  check $? "  only the new Mac may play"
  sign_there 'moving day'
  check $? "  the sign is there"
  : >"$SWITCHES/joined"
  guided new new
  guided_ok "New Mac: with a player in the game the whole part passes" PASS 'PASS  AT-15: it is your world'
  [ ! -e "$WORK/tmp/at14/good" ] && [ -z "$(ls -d "$DATA".incoming-* 2>/dev/null)" ]
  check $? "  no copy of the world is left behind by the test"
  id=$(grep -c '^PASS' "$WORK/tmp/at14/new.checks")
  ! grep -q '^FAIL' "$WORK/tmp/at14/new.checks" && [ "$id" -ge 40 ]
  check $? "  the checks of all its runs are kept together ($id)" "$(grep '^FAIL' "$WORK/tmp/at14/new.checks" | head -3 | tr '\n' ' ')"
  rm -f "$SWITCHES/joined"
  mk stop

  guided old after
  guided_ok "Old Mac, afterwards: it refuses, and a development world runs" PASS 'PASS  Development world: it refuses the backup of the moved world'
  on old
  [ "$(rec old state)" = handed-off ] && [ "$(tree_sum "$moved")" = "$WORLD_SUM" ] && [ -z "$(containers "$PROJECT")" ]
  check $? "  the moved world stays retired and unchanged"
  ! cat "$PAIR"/*/repo/tmp/test-results/guided-*.txt | grep -Eq "TestPlayerOne|rehearsal-mac|moving day|5 200 -5|$(id -un)|$CODE|/Users/"
  check $? "The results files hold no name, sign, code, or folder"
}

# --- Run ------------------------------------------------------------------------------------------------------------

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
  wait_groups
  for name in "$@"; do
    [ ! -s "$T/log.$name" ] || show "$T/log.$name"
    if [ ! -e "$T/end.$name" ]; then printf 'FAIL  The group "%s" ran to its end\n' "$name" | tee -a "$RESULT"; fi
    if grep -Eq 'unbound variable|syntax error|command not found' "$T/err.$name" 2>/dev/null; then
      printf 'FAIL  No script error in the group "%s"\n      %s\n' "$name" "$(grep -E 'unbound variable|syntax error|command not found' "$T/err.$name" | head -1)" | tee -a "$RESULT"
    fi
  done
}
wait_groups() { wait; }
GROUPS_RUNNING=0
queue() { # queue NAME FUNCTION ARG...: six at a time, so that the Mac stays usable
  group "$@"
  GROUPS_RUNNING=$((GROUPS_RUNNING + 1))
  [ $((GROUPS_RUNNING % 6)) -ne 0 ] || wait_groups
}

echo "(results are printed in blocks)"
if runs moves; then
  group there there_and_back
  group cancel cancelling
  group recovery recovery
  gather there cancel recovery
  LOG="$T/log.broken"
  say "" && say "4.2 A broken record during a move, then the typed way out"
  BROKEN=""
  for side_state in old:retired old:handed-off new:setup new:placing; do
    for how in missing empty cut unreadable foreign; do
      # A complete move waits for its last step only: recovery refuses there.
      s=${side_state%%:*} st=${side_state#*:}
      queue "b-$s-$st-$how" broken "$s" "$st" "$how"
      BROKEN="$BROKEN $s-$st-$how"
    done
  done
  wait_groups
  for b in $BROKEN; do
    bad="no result"
    [ ! -e "$T/broken.b-$b" ] || bad=$(cat "$T/broken.b-$b")
    [ -z "$bad" ]
    check $? "$(printf '%s' "$b" | sed 's/^\([a-z]*\)-\(.*\)-\([a-z]*\)$/\1 Mac, \2, record \3/'): play stays blocked, no new world, and world-recover opens it" "$bad"
  done
  show "$LOG"
  LOG="$T/log.roams"
  say "" && say "4.2 Random commands on both Macs, some killed: never two Macs that may play"
  for seed in 11 12 13 14 15 16 17 18; do queue "roam$seed" roam "$seed"; done
  wait_groups
  for seed in 11 12 13 14 15 16 17 18; do
    bad="no result" did=""
    [ ! -e "$T/roam.$seed" ] || IFS='|' read -r bad did <"$T/roam.$seed"
    [ -z "$bad" ]
    check $? "Run $seed: $(cat "$T/roam.$seed.n" 2>/dev/null)" "$bad after:$did"
  done
  show "$LOG"
fi
if runs cases; then
  group case1 case_1
  group case2 case_2
  group case3 case_3
  group case4 case_4
  gather case1 case2 case3 case4
fi
if runs stops; then
  group counts counts
  gather counts
  LOG="$T/log.kills"
  say "" && say "4.2 Killed (kill -9) at every step of both sides, then the retry"
  n=0
  for what in out in abort cancel; do
    case "$what" in out | in) points=20 ;; *) points=8 ;; esac
    if ! list=$(spread "$T/count.$what" "$points"); then fail "The commands of $what are counted"; continue; fi
    case "$what" in
      out) list="in:mo_until_proven in:mo_remove_container in:mo_rename in:mo_remove_schedule in:mo_hand_off in:ws_write_handoff $list" ;;
      in) list="in:mi_get_files in:mi_gate_backup in:mi_gate_world in:mi_gate_handoff in:mi_gate_complete in:mi_place $list" ;;
    esac
    for where in $list; do
      n=$((n + 1))
      queue "k$n" killed "k$n" "$what" "$where"
    done
  done
  wait_groups
  i=0
  while [ "$i" -lt "$n" ]; do
    i=$((i + 1))
    what="?" where="?" states="?" bad="no result"
    [ ! -s "$T/kill.k$i" ] || IFS='|' read -r what where states bad <"$T/kill.k$i"
    where=$(printf '%s' "$where" | sed 's/^in:/before /; s/^at:/before command /')
    [ -z "$bad" ]
    check $? "move-$what killed $where (old Mac, new Mac: $states): never two, and the retry finishes" "$bad"
  done
  show "$LOG"
fi

LOG="$T/log.boot0"
: >"$LOG"
blocker=""
if ! runs boot && ! runs guided; then
  blocker="--no-boot was given."
elif ! boot_lock; then
  blocker="Another suite kept its test server running for too long."
else
  blocker=$(boot_blocker)
fi
if [ "${1:-}" = --part ] && ! runs boot && ! runs guided; then
  :
elif [ -n "$blocker" ]; then
  say "" && skip "With real servers" "$blocker"
  show "$LOG"
else
  printf '\n(booting test servers next to yours; this takes a few minutes)\n'
  # One after the other: never two test servers at once.
  if runs boot; then group boot boot_group; gather boot; fi
  if runs guided; then group guided guided_group; gather guided; fi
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
[ "$(ssh_port_open)" = "$SSH_BEFORE" ]
check $? "Remote Login is as it was ($SSH_BEFORE)"
! grep -Eq '/Users/|IOPlatformUUID|TestPlayer|rehearsal-mac' "$RESULT"
check $? "The results name no home folder, player, or Mac"
show "$LOG"
finish

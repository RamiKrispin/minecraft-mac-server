#!/bin/bash
# Tests for scripts/players.sh and its make commands: names, the allowlist,
# operators, disconnecting, a stopped server, and that no password is shown.
#
# Usage:
#   scripts/test-players.sh             everything, about a minute
#   scripts/test-players.sh --no-boot   without the part that boots a server
#
# Your server can keep running. Everything happens in temporary copies of the
# repository under tmp/, each with its own Compose project name, .env, and data
# folder. Your world, your player lists, and your server's container are never
# touched.
#
# Most checks run against a stand-in "docker" that acts as the server, so that
# faults can be planted. The last part uses a real Paper server in a copy
# (disposable world, 1 GB heap, 127.0.0.1 on a free port other than 25565). It
# starts in the background at once. It is skipped unless MINECRAFT_EULA=TRUE is
# in the .env of this checkout, or of the main checkout when this is a Git
# worktree; that one line is the only thing read from your .env.
#
# Optional: in a terminal, the script first asks for a real Java account name,
# to check the account lookup at Mojang. Press Return to leave it out. The name
# goes only to the throwaway server, which looks it up at Mojang. It is never
# saved.
#
# Needs Docker Desktop running and the pinned image already present (nothing is
# pulled). Must run on the stock macOS /bin/bash 3.2.
# Results are printed and saved under tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
BOOT=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-boot) BOOT=0 ;;
  *) echo "Usage: scripts/test-players.sh [--no-boot]" >&2; exit 2 ;;
esac
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-pl-$$"
RESULT_REL="tmp/test-results/players-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
SENTINEL=players-test-sentinel-value

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT NAME MAKEFLAGS MAKEOVERRIDES

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/players-test.XXXXXX") || exit 1
FAKE="$T/fake"                # the copy that talks to the stand-in docker
# Your real settings file, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_ENV=$SETTINGS_ENV
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
LIVE="$T/live"                # the copy with the real throwaway server
STATE="$T/state"              # what the stand-in does
SECRET="$T/secret"
BOOT_PID=""

PASSED=0
FAILED=0
SKIPPED=0
OUT=""
RC=0
: >"$RESULT"
: >"$SECRET"

say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() {
  FAILED=$((FAILED + 1))
  say "FAIL  $1"
  [ -z "${2:-}" ] || say "      $2"
}
skip() {
  SKIPPED=$((SKIPPED + 1))
  say "SKIP  $1"
  [ -z "${2:-}" ] || say "      $2"
}
# check STATUS NAME [DETAIL]
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

cleanup() {
  if [ -n "$BOOT_PID" ]; then
    kill "$BOOT_PID" 2>/dev/null
    wait "$BOOT_PID" 2>/dev/null
  fi
  if [ -d "$LIVE" ]; then
    (cd "$LIVE" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  fi
  rm -rf "${T:?}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# make itself exits 2 when a script fails, whatever the script's own code.
expect() { # expect NAME WANT_RC PATTERN
  if printf '%s\n' "$OUT" | grep -qF "$SENTINEL" || { [ -s "$SECRET" ] && printf '%s\n' "$OUT" | grep -qF -f "$SECRET"; }; then
    fail "$1" "the output shows a password"
  elif [ "$RC" -ne "$2" ]; then
    fail "$1" "exit code $RC, expected $2. Output: $(printf '%s' "$OUT" | grep -E 'PASS|FAIL|error' | head -2 | tr '\n' ' ')"
  elif ! printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    fail "$1" "output lacks /$3/. Output: $(printf '%s' "$OUT" | grep -E 'PASS|FAIL|WARN' | head -2 | tr '\n' ' ')"
  else
    pass "$1"
  fi
}

container_state() {
  local ids
  ids=$(docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$1" 2>/dev/null)
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker inspect --format '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' $ids 2>/dev/null
}

make_copy() { # make_copy DIR PROJECT PORT
  mkdir -p "$1/config" "$1/scripts/lib" "$1/runtime/data" || return 1
  cp "$ROOT/Makefile" "$1/" &&
    cp "$ROOT/config/versions.env" "$1/config/" &&
    cp "$ROOT/scripts/server.sh" "$ROOT/scripts/players.sh" "$1/scripts/" &&
    cp "$ROOT/scripts/lib/settings.sh" "$1/scripts/lib/" || return 1
  sed "s/^name: .*/name: $2/" "$ROOT/compose.yaml" >"$1/compose.yaml"
  sed "s/published: \"25565\"/published: \"$3\"/" "$ROOT/compose.minecraft.yaml" >"$1/compose.minecraft.yaml"
  sed -e 's/^MC_HEAP_SIZE=.*/MC_HEAP_SIZE=1G/' -e 's/^MINECRAFT_EULA=.*/MINECRAFT_EULA=TRUE/' "$ROOT/.env.example" >"$SETTINGS/.env"
  grep -qx "name: $2" "$1/compose.yaml" && grep -q "published: \"$3\"" "$1/compose.minecraft.yaml"
}

say "Player command checks (scripts/players.sh), $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
say "Uncommitted changes included: $(git -C "$ROOT" status --porcelain -- scripts Makefile compose.yaml compose.minecraft.yaml | wc -l | tr -d ' ') file(s)"
say "Test project: $TEST_PROJECT"
say ""

if ! docker info >/dev/null 2>&1; then
  skip "All checks" "Docker is not running. Start Docker Desktop and run again."
  say "Result: INCOMPLETE"
  exit 1
fi
REAL_BEFORE=$(container_state "$REAL_PROJECT")

# --- Start the throwaway server in the background -----------------------------

eula_accepted() {
  local f
  for f in "$REAL_ENV" "$ROOT/.env" "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/../.env"; do
    [ -r "$f" ] || continue
    sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && return 0
  done
  return 1
}
# Free memory in the Docker engine, in MB: its total minus what containers use.
engine_free_mb() {
  local total
  total=$(docker info --format '{{.MemTotal}}')
  docker stats --no-stream --format '{{.MemUsage}}' | awk -v t="$total" '
    { v = $1 + 0; if ($1 ~ /GiB/) v *= 1024; else if ($1 ~ /KiB/) v /= 1024; else if ($1 !~ /MiB/) v = 0; used += v }
    END { printf "%d", t / 1048576 - used }'
}
PORT=25590
while nc -z -G 1 127.0.0.1 "$PORT" >/dev/null 2>&1 && [ "$PORT" -lt 25600 ]; do PORT=$((PORT + 1)); done

BLOCKER=""
if [ "$BOOT" -eq 0 ]; then
  BLOCKER="--no-boot was given."
elif ! eula_accepted; then
  BLOCKER="The Minecraft EULA is not accepted in your .env (MINECRAFT_EULA)."
elif ! docker image inspect "$(sed -n 's/^MINECRAFT_IMAGE=//p' "$ROOT/config/versions.env")" >/dev/null 2>&1; then
  BLOCKER="The pinned image is not on this Mac."
elif [ "$PORT" -ge 25600 ]; then
  BLOCKER="No free port between 25590 and 25599."
elif [ "$(engine_free_mb)" -lt 2048 ]; then
  BLOCKER="Docker has less than 2 GB of memory free. Stop other containers and run again."
fi

ACCOUNT=""
if [ -z "$BLOCKER" ] && [ -t 0 ]; then
  printf 'Optional: a real Java account name to look up (not saved), or Return to leave it out: '
  IFS= read -r ACCOUNT
  if [ -n "$ACCOUNT" ] && ! [[ "$ACCOUNT" =~ ^[A-Za-z0-9_]{3,16}$ ]]; then
    printf 'That is not a Java account name; leaving it out.\n'
    ACCOUNT=""
  fi
fi

boot_server() { # runs in the background; exits 0 once the server is healthy
  local cid i=0
  cd "$LIVE" || exit 1
  docker compose --env-file "$SETTINGS/.env" create --quiet-pull >/dev/null 2>&1 && docker compose --env-file "$SETTINGS/.env" start >/dev/null 2>&1 || exit 1
  cid=$(docker compose --env-file "$SETTINGS/.env" ps -a -q)
  while [ "$i" -lt 300 ]; do
    [ "$(docker inspect --format '{{.State.Health.Status}}' "$cid" 2>/dev/null)" != healthy ] || exit 0
    sleep 1
    i=$((i + 1))
  done
  exit 1
}
if [ -z "$BLOCKER" ]; then
  if ! make_copy "$LIVE" "$TEST_PROJECT" "$PORT"; then
    fail "The copy for the throwaway server has its own project name and port" "Nothing else was run."
    exit 1
  fi
  # Two made-up accounts the server already knows, so it needs no lookup.
  printf '[{"name":"McmsTestOne","uuid":"11111111-1111-4111-8111-111111111111","expiresOn":"2099-01-01 00:00:00 +0000"},{"name":"McmsTestTwo","uuid":"22222222-2222-4222-8222-222222222222","expiresOn":"2099-01-01 00:00:00 +0000"}]\n' >"$LIVE/runtime/data/usercache.json"
  boot_server &
  BOOT_PID=$!
fi

# --- The stand-in server ------------------------------------------------------

mkdir -p "$STATE" "$T/shims"
if ! make_copy "$FAKE" "$TEST_PROJECT-fake" 25565; then
  fail "The copy for the stand-in has its own project name" "Nothing else was run."
  exit 1
fi
# Shorter waits for changes that never come.
sed -i '' 's/^PL_SETTLE=5 .*/PL_SETTLE=2/' "$FAKE/scripts/players.sh"
DATA="$FAKE/runtime/data"
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER STATE DATA SENTINEL

# Knows a few accounts and answers as Paper 26.3 build 273 does (checked
# 2026-12-22). $STATE/mode holds the planted faults; $STATE/online who is online.
cat >"$T/shims/docker" <<'SHIM'
#!/usr/bin/perl
use strict; use warnings; use JSON::PP;
my ($S, $D) = @ENV{qw(STATE DATA)};
sub slurp { local $/; open(my $h, '<', $_[0]) or return ''; my $x = <$h>; $x // '' }
sub spew { open(my $h, '>', $_[0]) or die; print $h $_[1]; close $h }
my $mode = ' ' . join(' ', split(' ', slurp("$S/mode"))) . ' ';
sub on { $mode =~ / \Q$_[0]\E / }
if ("@ARGV" =~ /^compose --env-file \S+ config/) {
  (my $k = "@ARGV") =~ s/\W/_/g;
  system("'$ENV{REAL_DOCKER}' @ARGV > '$S/$k'") == 0 or exit 1 unless -s "$S/$k";
  print slurp("$S/$k"); exit 0;
}
if ($ARGV[0] eq 'info') { exit(on('docker-down') ? 1 : 0) }
if ($ARGV[0] eq 'ps') { print "fakecontainer\n" unless on('no-container'); exit 0 }
if ($ARGV[0] eq 'inspect') {
  if ("@ARGV" =~ /\.Mounts/) { print on('other-folder') ? "/somewhere/else\n" : "$D\n"; exit 0 }
  my ($s, $h) = on('exited') ? ('exited', 'unhealthy') : on('starting') ? ('running', 'starting') : on('restarting') ? ('restarting', 'starting') : ('running', 'healthy');
  print "$s|$h|0|0|2026-12-22T00:00:00Z|false|/fake\n"; exit 0;
}
die "stand-in docker: unexpected: @ARGV\n" unless $ARGV[0] eq 'exec' && $ARGV[1] eq 'fakecontainer' && $ARGV[2] eq 'rcon-cli';
my @c = @ARGV[3 .. $#ARGV];
open(my $log, '>>', "$S/commands") or die; print $log join('|', @c), "\n"; close $log;
if (on('rcon-down')) { print "connect failed, password $ENV{SENTINEL}\n"; exit 1 }
my %acct = (alice => ['Alice', 'a1'], bobby => ['Bobby', 'b1'], carol_9 => ['Carol_9', 'c1'],
  newname => ['NewName', 'r1'], reused => ['Reused', 'x9']);
my $w = decode_json(slurp("$D/whitelist.json") || '[]');
my $o = decode_json(slurp("$D/ops.json") || '[]');
my @online = split(' ', slurp("$S/online"));
my $cmd = shift @c; my $sub = $cmd eq 'whitelist' ? shift(@c) : '';
if ($cmd eq 'list') { printf "There are %d of a max of 20 players online: %s\n", scalar @online, join(', ', @online); exit 0 }
if ($sub eq 'list') {
  my @n = map { $_->{name} } @$w;
  @n = () if on('memory-differs');
  print @n ? "There are " . @n . " whitelisted player(s): " . join(', ', @n) . "\n" : "There are no whitelisted players\n"; exit 0;
}
my $name = shift @c;
sub gone { my $n = lc shift; spew("$S/online", join("\n", grep { lc $_ ne $n } @online)) }
if ($cmd eq 'kick') { if (on('kick-fails')) { print "No player was found\n" } else { gone($name); print "Kicked $name\n" } exit 0 }
my $a = $acct{lc $name};
if (!$a) { print "That player does not exist\n"; exit 0 }
my ($real, $id) = @$a;
if ($sub eq 'add') {
  if (grep { $_->{uuid} eq $id } @$w) { print "Player is already whitelisted\n"; exit 0 }
  push @$w, { uuid => $id, name => $real };
  spew("$D/whitelist.json", encode_json($w)) unless on('add-lies');
  print on('odd-reply') ? "password $ENV{SENTINEL}\n" : "Added $real to the whitelist\n";
} elsif ($sub eq 'remove') {
  if (!grep { $_->{uuid} eq $id } @$w) { print "Player is not whitelisted\n"; exit 0 }
  spew("$D/whitelist.json", encode_json([grep { $_->{uuid} ne $id } @$w])) unless on('remove-lies');
  gone($real) unless on('no-disconnect');
  print "Removed $real from the whitelist\n";
} elsif ($cmd eq 'op') {
  if (grep { $_->{uuid} eq $id } @$o) { print "Nothing changed. The player is already an operator\n"; exit 0 }
  push @$o, { uuid => $id, name => $real, level => 4 };
  spew("$D/ops.json", encode_json($o)) unless on('op-lies');
  print "Made $real a server operator\n";
} elsif ($cmd eq 'deop') {
  if (!grep { $_->{uuid} eq $id } @$o) { print "Nothing changed. The player is not an operator\n"; exit 0 }
  spew("$D/ops.json", encode_json([grep { $_->{uuid} ne $id } @$o])) unless on('deop-lies');
  print "Made $real no longer a server operator\n";
} else { print "Unknown or incomplete command\n" }
SHIM
chmod +x "$T/shims/docker"

# reset [MODE...]: empty lists, nobody online, the given faults.
reset() {
  printf '[]\n' >"$DATA/whitelist.json"
  printf '[]\n' >"$DATA/ops.json"
  : >"$STATE/online"
  : >"$STATE/commands"
  printf '%s\n' "$*" >"$STATE/mode"
}
mode() { printf '%s\n' "$*" >"$STATE/mode"; }
online() { printf '%s\n' "$@" >"$STATE/online"; }
pl() { # pl ARGS...: players.sh with the stand-in
  OUT=$(cd "$FAKE" && PATH="$T/shims:$PATH" ./scripts/players.sh "$@" 2>&1 </dev/null)
  RC=$?
}
mk() { # mk ARGS...: make with the stand-in
  OUT=$(cd "$FAKE" && PATH="$T/shims:$PATH" make "$@" 2>&1 </dev/null)
  RC=$?
}
listed() { grep -q "\"$1\"" "$DATA/whitelist.json"; }
is_op() { grep -q "\"$1\"" "$DATA/ops.json"; }

say "Names"
reset
bad=""
long=ABCDEFGHIJKLMNOPQ
for n in 'ab' "$long" 'two words' 'a;stop' 'a/stop' '/stop' '@a' '../ops' 'name$' '`id`' '$(id)' '-abc' 'a.b.c' 'Zoë_1' '"abc"' \
  $'abc\nstop' $'abc\n' $'abc\rstop' $'abc\tdef' ' abc' 'abc '; do
  for c in add remove op-add op-remove; do
    pl "$c" "$n"
    [ "$RC" -eq 2 ] && printf '%s\n' "$OUT" | grep -q 'not a Java account name' || bad="$bad $c:$(printf '%q' "$n")"
  done
done
[ -z "$bad" ]
check $? "Spaces, line breaks, ';', '/', '@', quotes, 2 and 17 characters are refused by all four commands" "Accepted:$bad"
[ ! -s "$STATE/commands" ]
check $? "  ... and nothing reached the server"
pl add ''
expect "An empty name is refused" 2 'name the player'
mk player-add
expect "make player-add without NAME explains itself" 2 'make player-add NAME='
OUT=$(cd "$FAKE" && NAME=Alice PATH="$T/shims:$PATH" make player-add 2>&1)
RC=$?
expect "A NAME left in the shell's environment is not used" 2 'name the player'
mk player-add "NAME=\$(shell touch $T/ran)x"
expect "make does not run a command hidden in NAME" 2 'not a Java account name'
mk player-add "NAME=x\"; touch $T/ran; \""
expect "  ... and neither does the shell" 2 'not a Java account name'
[ ! -e "$T/ran" ] && [ ! -s "$STATE/commands" ]
check $? "  ... nothing ran, and nothing reached the server"
pl add ABC
expect "3 characters are accepted" 1 'no Minecraft: Java Edition account named ABC'
pl add ABCDEFGHIJKLMNOP
expect "16 characters are accepted" 1 'no Minecraft: Java Edition account named ABCDEFGHIJKLMNOP'
pl
expect "No command shows the usage" 2 '^Usage'

say ""
say "Allowlist"
reset
mk players
expect "make players on empty lists" 0 'Allowlist \(0\)'
mk player-add NAME=alice
expect "make player-add adds the account and reads it back" 0 'PASS  Alice is on the allowlist'
listed Alice
check $? "  ... and it is in whitelist.json"
pl add Alice
expect "Adding it again says so" 0 'Alice was already on the allowlist'
pl add Nobody_here
expect "An account that does not exist is refused" 1 'no Minecraft: Java Edition account'
reset add-lies
pl add Alice
expect "The server says 'Added' but the list does not show it: FAIL" 1 'does not show on the allowlist'
reset odd-reply
pl add Alice
expect "An unexpected reply is not shown; the list decides" 0 'Alice is on the allowlist'
reset
printf '[{"uuid":"r1","name":"OldName"}]' >"$DATA/whitelist.json"
pl add NewName
expect "A renamed account that is listed under its old name is explained" 0 'under a name it had before'

reset
pl add Alice
pl add Bobby
online Alice Bobby
mk player-remove NAME=ALICE
expect "make player-remove removes it, in any letter case" 0 'PASS  Alice is off the allowlist'
! listed Alice && listed Bobby && [ "$(cat "$STATE/online")" = Bobby ]
check $? "  ... and it is offline, while the other player stays listed and online"
pl remove Alice
expect "Removing a name that is not listed fails, so a typo is noticed" 1 'was not on the allowlist, so nothing was removed'
pl add Alice
pl op-add Alice
pl remove Alice
expect "Removing an operator also takes the rights away" 0 'Alice is no longer an operator'
! listed Alice && ! is_op Alice
check $? "  ... and both lists show it"
printf '[{"uuid":"a1","name":"Alice","level":4}]' >"$DATA/ops.json"
pl remove Alice
expect "An operator who is not on the allowlist loses the rights too" 0 'Alice is no longer an operator'
reset
pl add Alice
online Alice
mode no-disconnect
pl remove Alice
expect "A player the server leaves online is disconnected" 0 'Alice is not online'
grep -qx 'kick|Alice' "$STATE/commands" && [ ! -s "$STATE/online" ]
check $? "  ... with a kick"
reset
pl add Alice
online Alice
mode no-disconnect kick-fails
pl remove Alice
expect "A player who cannot be disconnected: FAIL" 1 'Alice is still online'
reset
pl add Alice
mode remove-lies
pl remove Alice
expect "The server says 'Removed' but the list still shows it: FAIL" 1 'still on the allowlist and can join'
reset
pl add Alice
pl op-add Alice
mode deop-lies
pl remove Alice
expect "Operator rights that stay: FAIL" 1 'Alice is still an operator'
! listed Alice
check $? "  ... but the player is still taken off the allowlist"
reset
printf '[{"uuid":"r1","name":"OldName"}]' >"$DATA/whitelist.json"
printf '[{"uuid":"r1","name":"OldName","level":4}]' >"$DATA/ops.json"
online NewName
pl remove OldName
expect "A renamed account cannot be removed by its old name, and the reason is given" 1 'use its new name'
pl remove NewName
expect "  ... its new name removes it" 0 'OldName is off the allowlist'
! listed OldName && ! is_op OldName && [ ! -s "$STATE/online" ]
check $? "  ... from both lists, and it is offline"

say ""
say "Operators"
reset
mk op-add NAME=Alice
expect "make op-add refuses a player who is not on the allowlist" 2 'not on the allowlist'
! grep -q '^op' "$STATE/commands"
check $? "  ... and the server is not asked"
pl add Alice
mk op-add NAME=alice
expect "make op-add makes an allowlisted player an operator" 0 'PASS  Alice is an operator'
printf '%s\n' "$OUT" | grep -n 'An operator can\|PASS' | head -1 | grep -q 'An operator can'
check $? "  ... and first says what an operator can do"
pl op-add Alice
expect "Doing it again says so" 0 'already an operator'
mk players
expect "make players marks the operator" 0 'Alice  \(operator\)'
mk op-remove NAME=alice
expect "make op-remove takes the rights away" 0 'Alice is no longer an operator'
listed Alice && ! is_op Alice
check $? "  ... and leaves the player on the allowlist"
pl op-remove Alice
expect "Removing rights the player does not have fails" 1 'is not an operator'
mode op-lies
pl op-add Alice
expect "The server says 'Made' but the list does not show it: FAIL" 1 'did not become an operator'
reset
printf '[{"uuid":"old","name":"Reused"}]' >"$DATA/whitelist.json"
pl op-add Reused
expect "A name that now belongs to another account gets no rights" 1 'belongs to another account'
! is_op Reused
check $? "  ... they are taken back at once"
reset
printf '[{"uuid":"a1","name":"Alice","level":4}]' >"$DATA/ops.json"
pl list
expect "make players warns about an operator who is not on the allowlist" 0 'WARN  Alice is an operator but not on the allowlist'

say ""
say "Server not ready"
for m in exited no-container docker-down starting restarting; do
  reset
  pl add Alice
  : >"$STATE/commands"
  mode "$m"
  bad=""
  for c in add remove op-add op-remove; do
    pl "$c" Alice
    [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -q 'Nothing was changed' || bad="$bad $c"
  done
  [ -z "$bad" ] && [ ! -s "$STATE/commands" ]
  check $? "$m: all four commands refuse and say that nothing was changed" "Not refused:$bad"
  pl list
  expect "  ... and make players shows the saved lists" 0 '^  Alice$'
done
reset other-folder
pl add Alice
expect "A server on another data folder is refused" 1 'different data folder'
[ ! -s "$STATE/commands" ]
check $? "  ... and gets no command"
reset rcon-down
for c in list 'add Alice' 'remove Alice'; do
  # shellcheck disable=SC2086
  pl $c
  expect "A server that does not answer: '$c' fails without showing its output" 1 'did not answer'
done
reset
printf 'not json' >"$DATA/whitelist.json"
pl list
expect "A damaged whitelist.json is reported, not shown as empty" 1 'whitelist.json in the data folder cannot be read'
reset
pl add Alice
mode memory-differs
pl list
expect "A running allowlist that differs from the saved one gives a warning" 0 'WARN  The running server'
reset
OUT=$(cd "$FAKE" && COMPOSE_PROJECT_NAME=other PATH="$T/shims:$PATH" ./scripts/players.sh add Alice 2>&1)
RC=$?
expect "COMPOSE_PROJECT_NAME, which would name another server, is refused" 1 'COMPOSE_PROJECT_NAME is set'

# --- A real server ------------------------------------------------------------

say ""
say "A real Paper server (disposable)"
live() { # live ARGS...: make in the copy with the real throwaway server
  OUT=$(cd "$LIVE" && make "$@" 2>&1 </dev/null)
  RC=$?
}
if [ -n "$BLOCKER" ]; then
  skip "The commands against a real server" "$BLOCKER"
else
  say "      (waiting for the throwaway server, started at the beginning)"
  wait "$BOOT_PID"
  RC=$?
  BOOT_PID=""
  if [ "$RC" -ne 0 ]; then
    fail "The throwaway server starts" "Not healthy within 5 minutes, or it could not be created."
  else
    pass "The throwaway server starts"
    sed -n 's/^password=//p' "$LIVE/runtime/data/.rcon-cli.env" | tr -d "\"'" | sed '/^$/d' >"$SECRET"
    [ -s "$SECRET" ]
    check $? "Its RCON password is known to this test, to look for it in every output"
    live players
    expect "make players: nobody listed, nobody online" 0 'Online \(0\)'
    live player-add NAME=mcmstestone
    expect "make player-add adds an account" 0 'McmsTestOne is on the allowlist \(read back'
    live player-add NAME=McmsTestOne
    expect "  ... and says when it is already there" 0 'already on the allowlist'
    live player-add NAME="zq9_$(printf '%05d' $RANDOM)_xq"
    expect "An account that does not exist is refused" 2 'no Minecraft: Java Edition account'
    live op-add NAME=McmsTestTwo
    expect "make op-add refuses a player who is not on the allowlist" 2 'not on the allowlist'
    live op-add NAME=McmsTestOne
    expect "make op-add gives operator rights" 0 'McmsTestOne is an operator'
    live op-remove NAME=McmsTestOne
    expect "make op-remove takes them away" 0 'no longer an operator'
    live op-add NAME=McmsTestOne
    live player-add NAME=McmsTestTwo
    live player-remove NAME=McmsTestOne
    expect "make player-remove removes an operator from both lists" 0 'McmsTestOne is off the allowlist'
    live players
    if printf '%s\n' "$OUT" | grep -q '^  McmsTestTwo$' && ! printf '%s\n' "$OUT" | grep -q McmsTestOne; then
      pass "make players shows only the other player"
    else
      fail "make players shows only the other player"
    fi
    if [ -n "$ACCOUNT" ]; then
      # Fixed texts only: no output of these commands may reach the results.
      live player-add "NAME=$ACCOUNT"
      check "$RC" "A real account (name not saved) is found at Mojang and added"
      live player-remove "NAME=$ACCOUNT"
      check "$RC" "  ... and removed"
    else
      say "NOTE  Optional check left out: looking up a real account at Mojang (no name given)"
    fi
    (cd "$LIVE" && docker compose --env-file "$SETTINGS/.env" stop >/dev/null 2>&1)
    live player-add NAME=McmsTestOne
    expect "With the server stopped, make player-add refuses" 2 'The server is stopped'
    live players
    expect "  ... and make players shows the saved list" 0 '^  McmsTestTwo$'
  fi
  (cd "$LIVE" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
fi

say ""
say "Your server"
[ "$(container_state "$REAL_PROJECT")" = "$REAL_BEFORE" ]
check $? "The container of $REAL_PROJECT is unchanged and was not restarted"
[ -z "$(container_state "$TEST_PROJECT")" ]
check $? "No test container is left"

say ""
say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
say "Results saved to $RESULT_REL"
if grep -qF "$SENTINEL" "$RESULT" || { [ -s "$SECRET" ] && grep -qF -f "$SECRET" "$RESULT"; }; then
  rm -f "${RESULT:?}"
  echo "FAIL: a password appeared in the results, so the results file was deleted." >&2
  exit 1
fi
if [ "$FAILED" -gt 0 ]; then
  say "Result: FAIL"
  exit 1
elif [ "$SKIPPED" -gt 0 ]; then
  say "Result: INCOMPLETE (a check was skipped)"
  exit 1
fi
say "Result: PASS"

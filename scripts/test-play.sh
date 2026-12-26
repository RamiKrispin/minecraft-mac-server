#!/bin/bash
# The guided play test of v0.1.0, on your running server: AT-15 (you can join),
# AT-05 (an account that is not on the allowlist cannot), and AT-16 (another
# device cannot reach the server).
#
# Usage:
#   scripts/test-v0.1.0.sh --play    the usual way; it also fills in the
#                                    acceptance table
#   scripts/test-play.sh             only this part
#
# It gives one instruction at a time and reads the server log, so you do not have
# to report what you did. Every wait has a time limit; "s" and Return skips a
# step, "q" and Return ends the test.
#
# What it changes on your server:
#   - It takes a backup labelled pre-play-test first (make backup in the main
#     checkout). That backup is kept until you delete it.
#   - It adds your Java account to the allowlist if it is not there.
#   - For AT-05 it takes that account off for a few minutes. It puts the account,
#     and operator rights if it had them, back at the end of that step, and also
#     after Control-C, a closed terminal, "kill", or a time limit. Only "kill -9"
#     or a power loss cannot be caught; starting the test again then adds the
#     account back.
#   - For AT-16 it can open a small page on your home network for a few minutes,
#     only after you agree, to prove that the other device reaches this Mac. The
#     page shows fixed text and gives no access to the Mac or the server.
# It does not stop or restart the server, and changes no setting.
#
# Names, account IDs, and network addresses are shown on the screen only, never
# in the results file: tmp/test-results/play-<time>.txt.
# Exit code: 0 PASS, 1 FAIL or INCOMPLETE, 2 usage error, 130 Control-C.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '6,9p' "$0" | sed 's/^# \{0,1\}//'; }
case "$#:${1:-}" in
  0:) ;;
  1:-h | 1:--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
if ! [ -t 0 ]; then
  echo "error: the guided test asks questions, so run it in a terminal." >&2
  exit 2
fi

WAIT_ANSWER=900   # seconds for a question
WAIT_FIRST=1800   # the first join: the game may still have to download
WAIT_GAME=900     # the other steps in the game
WAIT_DEVICE=900   # the second device
SETTLE=10         # tries, one second apart, for a file to show a change

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT
CONTAINER="$(sed -n 's/^name: *//p' compose.yaml)-minecraft-1"
PORT=$(sed -n 's/^ *published: *"\([0-9]*\)".*/\1/p' compose.minecraft.yaml)
RCON_PORT=25575
MC=$(sed -n 's/^MINECRAFT_VERSION=//p' config/versions.env)

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP NAME MAKEFLAGS MFLAGS MAKEOVERRIDES

RESULT_REL="tmp/test-results/play-$(date '+%Y%m%d-%H%M%S').txt"
RESULT="$ROOT/$RESULT_REL"
git check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2; exit 2; }
mkdir -p "$ROOT/tmp/test-results" || exit 2
T=$(mktemp -d "$ROOT/tmp/play-test.XXXXXX") || exit 2
: >"$RESULT"
# scripts/test-v0.1.0.sh reads which file this run wrote.
[ -z "${PLAY_RESULT_POINTER:-}" ] || printf '%s\n' "$RESULT" >"$PLAY_RESULT_POINTER"

N_PASS=0 N_FAIL=0 N_SKIP=0
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }      # screen and results file
show() { printf '%s\n' "$*"; }                        # screen only
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; }
skip() { N_SKIP=$((N_SKIP + 1)); say "  SKIP  $1"; [ -z "${2:-}" ] || say "        $2"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }
title() { say ""; say "=== $1"; }

CID="" DATA="" ACCOUNT="" ID="" LAN=""
MUST_RESTORE=0 WAS_OP=0
PAGE_PID=""
FINISHED=0
STARTED=0          # 1 once something on the server may have changed

# --- Put the account back, whatever happens ------------------------------------------

signals_off() { trap '' INT TERM HUP; }
# signals_hold: finish the step first, then stop (signals_on does that).
HELD=0
signals_hold() {
  trap 'HELD=130' INT
  trap 'HELD=143' TERM
  trap 'HELD=129' HUP
}
signals_on() {
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'terminal_gone' HUP
  local held=$HELD
  HELD=0
  case "$held" in 0) ;; 129) terminal_gone ;; *) exit "$held" ;; esac
}
# bash keeps text it could not write to a closed terminal and puts it into the
# next file or pipe, which would break the repair and put names in the results.
terminal_gone() {
  exec >/dev/null 2>&1
  exit 129
}

# in_list FILE: is the account (by its ID) in whitelist.json or ops.json?
in_list() { id_of "$1" "$ACCOUNT" "$ID" >/dev/null; }
# id_of FILE NAME [ID]: prints "ID<TAB>name<TAB>level<TAB>bypass" of the entry.
id_of() {
  WANT_NAME=$2 WANT_ID=${3:-} perl -MJSON::PP -e '
    local $/; open(my $h, "<", $ARGV[0]) or exit 1;
    my $l = eval { decode_json(<$h>) }; ref $l eq "ARRAY" or exit 1;
    for (@$l) {
      my ($n, $u) = map { $_ // "" } @$_{"name", "uuid"};
      next unless length $ENV{WANT_ID} ? lc $u eq lc $ENV{WANT_ID} : lc $n eq lc $ENV{WANT_NAME};
      print join("\t", $u, $n, $_->{level} // "", $_->{bypassesPlayerLimit} ? 1 : 0), "\n"; exit 0;
    }
    exit 1' "$DATA/$1" 2>/dev/null
}
wait_list() { # wait_list yes|no FILE
  local i=0
  while [ "$i" -lt "$SETTLE" ]; do
    if in_list "$2"; then [ "$1" = no ] || return 0; else [ "$1" = yes ] || return 0; fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

restore_account() {
  local i=0 ok=0
  [ "$MUST_RESTORE" -eq 1 ] || return 0
  signals_off
  show ""
  show "Putting your account back on the allowlist. Please wait ..."
  while [ "$i" -lt 4 ]; do
    [ "$i" -eq 0 ] || sleep 3
    i=$((i + 1))
    players add "$ACCOUNT"
    in_list whitelist.json || continue
    if [ "$WAS_OP" -eq 1 ] && ! in_list ops.json; then
      players op-add "$ACCOUNT"
      in_list ops.json || continue
    fi
    ok=1
    break
  done
  MUST_RESTORE=0
  if [ "$ok" -eq 1 ]; then
    pass "AT-05: the account is back on the allowlist (read back from whitelist.json)"
    [ "$WAS_OP" -eq 0 ] || pass "AT-05: its operator rights are back (read back from ops.json)"
  else
    fail "AT-05: the account is back on the allowlist" "It is NOT back, or not completely. The screen shows how to add it."
    show ""
    show "Add it yourself when the server runs:"
    show "  docker exec $CONTAINER rcon-cli whitelist add $ACCOUNT"
    [ "$WAS_OP" -eq 0 ] || show "  docker exec $CONTAINER rcon-cli op $ACCOUNT"
  fi
  signals_on
  [ "$ok" -eq 1 ]
}

stop_page() {
  [ -n "$PAGE_PID" ] || return 0
  kill "$PAGE_PID" 2>/dev/null
  wait "$PAGE_PID" 2>/dev/null
  PAGE_PID=""
}

on_exit() {
  local rc=$?
  signals_off
  stop_page
  restore_account
  signals_off
  if [ "$FINISHED" -eq 0 ]; then
    say ""
    if [ "$STARTED" -eq 0 ]; then
      say "Stopped before anything on the server was changed."
    else
      say "Stopped before the end."
      [ -z "$ACCOUNT" ] || show "Your account stays on the allowlist, and the backup is kept."
    fi
    summary
    [ "$rc" -ne 0 ] || rc=1
  fi
  rm -rf "${T:?}"
  exit "$rc"
}

# The results file must hold no name, ID, or address. Checked, not assumed.
check_result_file() {
  local v found=0
  for v in "$ACCOUNT" "$ID" "$(printf '%s' "$ID" | tr -d -)" "$LAN"; do
    [ -n "$v" ] || continue
    if grep -qiwF -- "$v" "$RESULT"; then
      found=1
      V=$v perl -pi -e 's/\Q$ENV{V}\E/<removed>/gi' "$RESULT"
    fi
  done
  [ "$found" -eq 0 ] || fail "The results file held a name, ID, or address; it was removed from the file"
}

summary() {
  check_result_file
  say ""
  say "Summary: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped"
  if [ "$N_FAIL" -gt 0 ]; then
    say "Result: FAIL"
  elif [ "$FINISHED" -eq 0 ] || [ "$N_SKIP" -gt 0 ]; then
    say "Result: INCOMPLETE (nothing failed, but not every step was done)"
  else
    say "Result: PASS"
  fi
  say "Saved: $RESULT_REL"
}
finish() {
  FINISHED=1
  summary
  [ "$N_FAIL" -eq 0 ] && [ "$N_SKIP" -eq 0 ]
  exit $?
}
# A terminal that goes away must not stop the clean-up in the middle of a line.
trap '' PIPE
trap on_exit EXIT
signals_on

# --- Questions, and waiting for the server log ------------------------------------------

# read_key SECONDS: one line from the terminal into KEY. Returns 1 when none came.
# A terminal that is gone answers at once, again and again: end the test then.
DEAD=0
read_key() {
  local from=$SECONDS
  KEY=""
  if IFS= read -r -t "$1" KEY; then DEAD=0; return 0; fi
  KEY=""
  if [ $((SECONDS - from)) -lt 1 ] && [ "$1" -gt 1 ]; then
    DEAD=$((DEAD + 1))
    [ "$DEAD" -lt 5 ] || terminal_gone
    sleep 1
  else
    DEAD=0
  fi
  return 1
}
# ask TEXT: the answer in KEY, "" after the time limit. "q" ends the test.
ask() {
  local from=$SECONDS
  printf '%s ' "$1"
  while [ $((SECONDS - from)) -lt "$WAIT_ANSWER" ]; do
    if read_key 10; then
      case "$KEY" in q | Q) exit 1 ;; esac
      return 0
    fi
  done
  show ""
  show "No answer within $((WAIT_ANSWER / 60)) minutes."
  return 1
}

mark() { # from now on, only newer log lines count
  sleep 1
  MARK=$(docker exec "$CID" date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)
  [ -n "$MARK" ] || { fail "The server answers"; exit 1; }
}
log_since() { docker logs --since "$MARK" "$CID" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | tr -d '\r'; }
# Log lines about the account, as Paper 26.3 build 273 writes them (checked
# 2026-12-22). A player's chat line starts with "<", so it cannot match.
JOINED() { printf '\\]: (System chat: )?%s( \\(formerly known as [^)]*\\))? joined the game$' "$ACCOUNT"; }
LEFT() { printf '\\]: (System chat: )?%s( \\(formerly known as [^)]*\\))? left the game$' "$ACCOUNT"; }
DENIED() { printf '\\]: [^<[].*not white-?listed on this server|\\]: [^<[].*multiplayer\\.disconnect\\.not_whitelisted'; }

# wait_log SECONDS PATTERN [OTHER]: 0 PATTERN came, 3 OTHER came first, 1 time
# limit, 2 skipped, 4 the server stopped.
wait_log() {
  local from=$SECONDS limit=$1 want=$2 other=${3:-} log hinted=0 next=60
  show "  Waiting for it in the server log (up to $((limit / 60)) minutes; s + Return skips, q + Return ends) ..."
  while :; do
    log=$(log_since)
    if [ -n "$other" ] && printf '%s\n' "$log" | grep -Eiq -- "$other"; then return 3; fi
    if printf '%s\n' "$log" | grep -Eiq -- "$want"; then return 0; fi
    if [ "$(docker inspect -f '{{.State.Running}}' "$CID" 2>/dev/null)" != true ]; then return 4; fi
    if [ "$hinted" -eq 0 ] && printf '%s\n' "$log" | grep -Eiq 'outdated (client|server)|incompatible (client|version)|multiplayer\.disconnect\.(outdated|incompatible)'; then
      hinted=1
      show "  The server saw a game of another version. Use the $MC installation in the launcher."
    fi
    if [ $((SECONDS - from)) -ge "$limit" ]; then return 1; fi
    if [ $((SECONDS - from)) -ge "$next" ]; then
      show "  ... still waiting ($((next / 60)) min)"
      next=$((next + 60))
    fi
    if read_key 2; then
      case "$KEY" in
        s | S) return 2 ;;
        q | Q) exit 1 ;;
      esac
    fi
  done
}
# not_done RC NAME: the SKIP or FAIL line for a wait that did not end well.
not_done() {
  case "$1" in
    1) skip "$2" "Not seen in the server log before the time limit." ;;
    2) skip "$2" "Skipped by the operator." ;;
    4) fail "$2" "The server stopped during the test." ;;
    *) fail "$2" ;;
  esac
}

# --- 1. Before anything changes ------------------------------------------------------------

say "Guided play test of v0.1.0, $(date '+%Y-%m-%d %H:%M %Z')"
say "Commit: $(git rev-parse HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"

title "1. Is everything ready? (nothing is changed yet)"
if ! docker info >/dev/null 2>&1; then
  fail "Docker Desktop is running" "Start Docker Desktop, then run 'make up' in the main checkout."
  exit 1
fi
if [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null)" != healthy ]; then
  fail "Your server is running and healthy" "Run 'make up' in the main checkout, wait for 'ready', then start this test again."
  exit 1
fi
CID=$(docker inspect -f '{{.Id}}' "$CONTAINER")
DATA=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$CID")
STATE_BEFORE=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.State.Running}}' "$CID")

# This checkout's commands, in a copy with its own settings folder, which holds
# the folders of your real server. MC_CONFIG_DIR is set for the copy only.
# Where the main checkout's code reads its settings: the settings folder, or
# the checkout itself while it is still on 0.0.3 or older.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 2
if [ -f "$MAIN/scripts/lib/settings.sh" ]; then REAL_ENV=$SETTINGS_ENV; else REAL_ENV="$MAIN/.env"; fi
env_value() { sed -n "s/^$1=//p" "$REAL_ENV" 2>/dev/null | tail -1 | tr -d '\r'; }
absolute() { case "$1" in ./*) printf '%s/%s' "$MAIN" "${1#./}" ;; *) printf '%s' "$1" ;; esac; }
COPY="$T/copy"
mkdir -p "$COPY/config" "$T/settings" && cp Makefile VERSION compose.yaml compose.minecraft.yaml "$COPY/" &&
  cp config/versions.env "$COPY/config/" && cp -R scripts "$COPY/scripts" &&
  (umask 077 && printf 'MC_DATA_DIR=%s\nMC_BACKUP_DIR=%s\nMC_BIND_ADDRESS=127.0.0.1\nMC_HEAP_SIZE=2G\n' \
    "$(absolute "$(env_value MC_DATA_DIR)")" "$(absolute "$(env_value MC_BACKUP_DIR)")" >"$T/settings/.env") &&
  (MC_CONFIG_DIR="$T/settings" && export MC_CONFIG_DIR && . scripts/lib/test-record.sh && test_record "$COPY" active) ||
  { fail "The commands of this checkout could be prepared"; exit 1; }
# The reply holds the account name, so it goes to the screen only.
players() {
  (trap '' INT TERM HUP; cd "$COPY" && MC_CONFIG_DIR="$T/settings" ./scripts/players.sh "$@") </dev/null >"$T/players" 2>&1
  local rc=$?
  sed '/^$/d; s/^/    /' "$T/players"
  return "$rc"
}
access_on() { # online mode, allowlist, and enforcement in the running server
  local k
  for k in online-mode white-list enforce-whitelist; do
    grep -qx "$k=true" "$DATA/server.properties" || return 1
  done
}

(cd "$COPY" && MC_CONFIG_DIR="$T/settings" ./scripts/healthcheck.sh) >"$T/health" 2>&1
if [ $? -eq 0 ]; then
  pass "make health finds no problem on your server"
else
  fail "make health finds no problem on your server" "$(grep '^  FAIL' "$T/health" | sed 's/^ *//' | tr '\n' ' ')"
  exit 1
fi
if access_on; then
  pass "AT-15: online mode and the allowlist are on"
else
  fail "AT-15: online mode and the allowlist are on"
  exit 1
fi
pass "The server runs Minecraft $MC, so that is the version to pick in the launcher"

launcher=""
for app in /Applications/Minecraft.app "$HOME/Applications/Minecraft.app"; do [ ! -d "$app" ] || launcher=$app; done
[ -n "$launcher" ] || launcher=$(mdfind "kMDItemCFBundleIdentifier == 'com.mojang.minecraftlauncher'" 2>/dev/null | head -1)
if [ -n "$launcher" ]; then
  pass "The Minecraft Launcher is installed"
else
  show ""
  show "I did not find the Minecraft Launcher on this Mac. To get it:"
  show "  1. Open https://www.minecraft.net/en-us/download and download the macOS version."
  show "  2. Open the downloaded file and drag Minecraft to the Applications folder."
  show "  3. Open it and sign in with the Microsoft account that owns Minecraft: Java Edition."
  show "Then start this test again. If you play with another launcher, you can go on now."
  ask "Press Return to stop here, or type c and Return to go on:"
  case "$KEY" in
    c | C) pass "A launcher is installed (reported by the operator)" ;;
    *)
      skip "The Minecraft Launcher is installed" "Install it, then run this test again."
      exit 1
      ;;
  esac
fi

show ""
show "What happens now, in about 15 minutes:"
show "  1. I take a backup of your world."
show "  2. You join the server, place a block, leave, and join again."
show "  3. I take your account off the allowlist for a moment, you try to join and are"
show "     refused, and I put it back."
show "  4. You check from a phone or another computer that it cannot reach the server."
show "You can stop at any time with Control-C. Your account is put back then, too."
ask "Press Return to begin, or q and Return to stop:" || exit 1

# --- 2. Backup and account --------------------------------------------------------------------

title "2. Backup and account"
STARTED=1
show "  Taking the backup ..."
(cd "$MAIN" && make -s backup LABEL=pre-play-test) </dev/null >"$T/backup" 2>&1
if [ $? -eq 0 ]; then
  pass "A backup labelled pre-play-test was taken and checked"
else
  fail "A backup labelled pre-play-test was taken and checked" "Nothing else was changed. Run 'make backup' in the main checkout to see why."
  grep -E '^  FAIL|error' "$T/backup"
  exit 1
fi

tries=0
while :; do
  show ""
  show "What is your Minecraft: Java Edition name? The launcher shows it at the top left."
  show "It is not your email address. It is not saved in the results."
  ask "Name:" || exit 1
  if ! [[ "$KEY" =~ ^[A-Za-z0-9_]{3,16}$ ]]; then
    show "  That is not a Java name: it has 3 to 16 letters, digits, or underscores."
  else
    ACCOUNT=$KEY
    if entry=$(id_of whitelist.json "$ACCOUNT"); then
      pass "The account is on the allowlist already"
      break
    fi
    show "  $ACCOUNT is not on the allowlist, so it cannot join yet. I add it now:"
    players add "$ACCOUNT"
    i=0
    until entry=$(id_of whitelist.json "$ACCOUNT"); do
      i=$((i + 1))
      [ "$i" -lt 3 ] || break
      sleep 1
    done
    if [ -n "$entry" ]; then
      pass "The account was added to the allowlist"
      break
    fi
    ACCOUNT=""
  fi
  tries=$((tries + 1))
  if [ "$tries" -ge 5 ]; then
    fail "The account is on the allowlist" "No name could be added."
    exit 1
  fi
done
ID=$(printf '%s' "$entry" | cut -f1)
ACCOUNT=$(printf '%s' "$entry" | cut -f2)      # as the server writes it
OP_ENTRY=$(id_of ops.json "$ACCOUNT" "$ID") && WAS_OP=1

# --- 3. AT-15 ------------------------------------------------------------------------------------

# What the server counted for this player: "distance placed". It is written when
# the player leaves. Tools, weapons, and food also count as "used", so they are
# left out.
player_stats() {
  local f
  f=$(find "$DATA/world" -type f -path '*stats*' -name "$ID.json" 2>/dev/null | head -1)
  [ -n "$f" ] || { echo "0 0"; return; }
  perl -MJSON::PP -e '
    local $/; open(my $h, "<", $ARGV[0]) or exit 1;
    my $s = (eval { decode_json(<$h>) } // {})->{stats} // {};
    my ($d, $b) = (0, 0);
    my $c = $s->{"minecraft:custom"} // {};
    /_one_cm$/ and $d += $c->{$_} for keys %$c;
    my $u = $s->{"minecraft:used"} // {};
    /_(?:pickaxe|axe|shovel|hoe|sword|spear|helmet|chestplate|leggings|boots|bucket|egg)$|:(?:bow|crossbow|trident|mace|shield|shears|bucket|apple|bread|potion|snowball|egg|map|stick)$/ or $b += $u->{$_} for keys %$u;
    print "$d $b\n"' "$f" 2>/dev/null || echo "0 0"
}

title "3. Join the server (AT-15)"
show "  If you have no $MC installation in the launcher yet:"
show "    Installations > New installation > Version: release $MC > Create."
show ""
show "  1. In the launcher, press Play on the $MC installation."
show "  2. In the game: Multiplayer > Add Server. Server address: localhost$([ "$PORT" = 25565 ] || printf ':%s' "$PORT")"
show "     Then Done, select the server, and Join Server."
STATS_BEFORE=$(player_stats)
mark
JOIN_OK=0 PLAYED=0
wait_log "$WAIT_FIRST" "$(JOINED)" "$(DENIED)"
rc=$?
if [ "$rc" -eq 3 ]; then
  fail "AT-15: the account joins (server log)" "The allowlist refused a player. Is the game signed in with the account you named?"
elif [ "$rc" -ne 0 ]; then
  not_done "$rc" "AT-15: the account joins (server log)"
else
  pass "AT-15: the account joins (server log)"
  JOIN_OK=1
  show ""
  show "  You are in. Now, in the game:"
  show "  1. Walk a few steps (W, A, S, D)."
  show "  2. Break a block of dirt or sand: hold the left mouse button on it. Pick it up."
  show "  3. Place it again: select it with the number keys, then right-click on the ground."
  show "  4. Leave: press Esc, then Disconnect."
  wait_log "$WAIT_GAME" "$(LEFT)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    not_done "$rc" "AT-15: the account leaves (server log)"
  else
    pass "AT-15: the account leaves (server log)"
    PLAYED=1
    i=0
    while [ "$i" -lt "$SETTLE" ]; do
      STATS=$(player_stats)
      [ "$STATS" = "$STATS_BEFORE" ] || break
      sleep 1
      i=$((i + 1))
    done
    if [ "${STATS% *}" -gt "${STATS_BEFORE% *}" ]; then
      pass "AT-15: the player moved (counted by the server)"
    else
      ask "The server counted no steps. Could you walk around? [y/n]" || KEY=""
      case "$KEY" in
        y | Y) pass "AT-15: the player moved (reported by the operator)" ;;
        n | N) fail "AT-15: the player moved" ;;
        *) skip "AT-15: the player moved" ;;
      esac
    fi
    if [ "${STATS#* }" -gt "${STATS_BEFORE#* }" ]; then
      pass "AT-15: the player placed a block (counted by the server)"
    else
      ask "The server counted no placed block. Did you place one, and did it stay? [y/n]" || KEY=""
      case "$KEY" in
        y | Y) pass "AT-15: the player placed a block (reported by the operator)" ;;
        n | N) fail "AT-15: the player placed a block" ;;
        *) skip "AT-15: the player placed a block" ;;
      esac
    fi
  fi
fi
if [ "$PLAYED" -eq 1 ]; then
  show ""
  show "  Now join once more: select the server, then Join Server."
  mark
  wait_log "$WAIT_GAME" "$(JOINED)" "$(DENIED)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "AT-15: the account joins again (server log)"
    show ""
    show "  Good. Leave again: Esc, then Disconnect. Keep the game open."
    wait_log "$WAIT_GAME" "$(LEFT)" || true
  else
    not_done "$rc" "AT-15: the account joins again (server log)"
  fi
else
  skip "AT-15: the account joins again (server log)" "The first visit was not finished."
fi
access_on
check $? "AT-15: online mode and the allowlist stayed on"

# --- 4. AT-05 ------------------------------------------------------------------------------------

title "4. An account that is not on the allowlist is refused (AT-05)"
online() { docker exec "$CID" rcon-cli list </dev/null 2>/dev/null | sed $'s/\x1b\\[[0-9;]*m//g' | sed 's/.*online://' | tr ', ' '\n\n' | grep -qixF -- "$ACCOUNT"; }
if [ "$JOIN_OK" -eq 0 ]; then
  # A refusal proves something only for an account that can join otherwise.
  skip "AT-05: a valid account that is not on the allowlist is refused" "The account has not joined in this run, so a refusal would prove nothing."
elif [ "$WAS_OP" -eq 1 ] && [ "$(printf '%s' "$OP_ENTRY" | cut -f3,4)" != "$(printf '4\t0')" ]; then
  skip "AT-05: a valid account that is not on the allowlist is refused" "Its operator rights have a special level, which this test could not put back."
elif online; then
  skip "AT-05: a valid account that is not on the allowlist is refused" "The account is still in the game. Leave it, then run this test again."
else
  show "  I take your account off the allowlist for this step, and put it back after it:"
  # Not interruptible: a removal that is cut off could arrive after the repair.
  signals_hold
  MUST_RESTORE=1
  mark
  players remove "$ACCOUNT"
  wait_list no whitelist.json
  gone=$?
  signals_on
  if [ "$gone" -ne 0 ]; then
    fail "AT-05: the account is off the allowlist (read back from whitelist.json)"
  else
    pass "AT-05: the account is off the allowlist (read back from whitelist.json)"
    show ""
    show "  Now try to join, as before: select the server, then Join Server."
    show "  The game should say that you are not whitelisted on this server."
    # The first of the two that happens decides.
    wait_log "$WAIT_GAME" "$(DENIED)" "$(JOINED)"
    rc=$?
    case "$rc" in
      0)
        if log_since | grep -Ei -- "$(DENIED)" | grep -qiF -e "$ACCOUNT" -e "$ID"; then
          pass "AT-05: a valid account that is not on the allowlist is refused (server log: not whitelisted)"
        else
          fail "AT-05: a valid account that is not on the allowlist is refused" "Another account was refused, not the one of this test."
        fi
        if log_since | grep -Eiq -- "$(JOINED)"; then
          fail "AT-05: the refused account never enters the world"
        else
          pass "AT-05: the refused account never enters the world"
        fi
        ;;
      3) fail "AT-05: a valid account that is not on the allowlist is refused" "It JOINED without being on the allowlist." ;;
      *) not_done "$rc" "AT-05: a valid account that is not on the allowlist is refused" ;;
    esac
  fi
  restore_account
fi

# --- 5. AT-16 ------------------------------------------------------------------------------------

title "5. Another device cannot reach the server (AT-16)"
listeners() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n//p'; }
l=$(listeners "$PORT")
[ -n "$l" ] && ! printf '%s\n' "$l" | grep -qv -e "^127\.0\.0\.1:$PORT\$" -e "^\[::1\]:$PORT\$"
check $? "AT-16: on this Mac, port $PORT is open on 127.0.0.1 only"
[ -z "$(listeners "$RCON_PORT")" ] && ! nc -z -G 2 127.0.0.1 "$RCON_PORT" >/dev/null 2>&1
check $? "AT-16: on this Mac, nothing listens on the console port $RCON_PORT"

iface=$(route -n get default 2>/dev/null | sed -n 's/^ *interface: *//p')
for i in "$iface" en0 en1 en2 en3 en4 en5 en6 en7; do
  case "$i" in en*) LAN=$(ipconfig getifaddr "$i" 2>/dev/null) ;; esac
  [ -z "$LAN" ] || break
done
second="AT-16: a second device cannot reach the server"
if [ -z "$LAN" ]; then
  skip "AT-16: this Mac's own network address refuses port $PORT" "This Mac is not connected to a home network."
  skip "$second" "This Mac is not connected to a home network."
else
  ! nc -z -G 3 "$LAN" "$PORT" >/dev/null 2>&1
  check $? "AT-16: this Mac's own network address refuses port $PORT"

  show ""
  show "  Take a phone, a tablet, or another computer that is on the same Wi-Fi as this Mac."
  show "  First we prove that it can reach this Mac at all. For that I open one small page"
  show "  on your home network, for a few minutes. It shows only a short text."
  ask "May I open that page? [y/N]" || KEY=""
  case "$KEY" in
    y | Y | yes)
      cat >"$T/page.pl" <<'PERL'
use strict; use warnings; use IO::Socket::INET;
my ($ip, $port, $seen, $game, $port_file) = @ARGV;
alarm 3600; $SIG{PIPE} = 'IGNORE';
my $s;
for my $p (8765 .. 8785) { $s = IO::Socket::INET->new(LocalAddr => $ip, LocalPort => $p, Listen => 5, ReuseAddr => 1) and last }
$s or exit 1;
open(my $f, '>', $port_file) or exit 1; print $f $s->sockport; close $f;
while (1) {
  my $c = $s->accept or next;
  my $peer = $c->peerhost // '';
  my $line = eval { local $SIG{ALRM} = sub { die }; alarm 5; my $l = <$c>; while (my $h = <$c>) { last if $h =~ /^\r?$/ } alarm 3600; $l };
  alarm 3600;
  next unless defined $line && $line =~ m{^GET };
  my $b = "<!doctype html><meta name=viewport content='width=device-width'><title>Test page</title>"
    . "<body style='font:20px sans-serif;margin:2em'><h1>Part 1 worked</h1><p>This device can reach the Mac.</p>"
    . "<p>Part 2: open <a href='http://$ip:$game'>http://$ip:$game</a>. It should NOT open.</p>"
    . "<p>Then answer the question on the Mac.</p>";
  print $c "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nContent-Length: " . length($b) . "\r\nConnection: close\r\n\r\n$b";
  close $c;
  # The Mac itself does not count as a second device.
  if ($peer ne $ip && $peer !~ /^127\./) { open(my $o, '>', $seen); print $o 1; close $o }
}
PERL
      perl "$T/page.pl" "$LAN" 0 "$T/seen" "$PORT" "$T/page-port" >/dev/null 2>&1 &
      PAGE_PID=$!
      i=0
      while [ ! -s "$T/page-port" ] && [ "$i" -lt 5 ]; do sleep 1; i=$((i + 1)); done
      if [ ! -s "$T/page-port" ]; then
        skip "$second" "The test page could not be opened."
      else
        show ""
        show "  Part 1. In the browser of the other device, type this address, with http:// in front:"
        show ""
        show "      http://$LAN:$(cat "$T/page-port")"
        show ""
        show "  If macOS asks whether perl may accept connections, choose Allow."
        show "  Waiting until the other device opens it (s + Return skips) ..."
        from=$SECONDS seen=0
        while [ $((SECONDS - from)) -lt "$WAIT_DEVICE" ]; do
          [ ! -e "$T/seen" ] || { seen=1; break; }
          if read_key 2; then case "$KEY" in s | S) break ;; q | Q) exit 1 ;; esac; fi
        done
        if [ "$seen" -eq 0 ]; then
          skip "$second" "The other device never reached this Mac, so nothing was proven. Is it on the same Wi-Fi, and not on a guest network?"
        else
          pass "AT-16: the second device can reach this Mac (seen by this Mac)"
          show ""
          show "  Part 2. On the same device, open this address (the page has a link to it):"
          show ""
          show "      http://$LAN:$PORT"
          show ""
          show "  Wait until the browser gives up; that can take a minute. What does it say?"
          show "    1  It cannot connect: refused, cannot open the page, or took too long"
          show "    2  Anything else: an empty page, strange text, or 'invalid response'"
          tries=0
          while :; do
            ask "Type 1 or 2 (s skips):" || KEY=s
            case "$KEY" in
              1) pass "$second (reported by the operator)"; break ;;
              2) fail "$second" "Reported by the operator: something answered. Run 'make stop' and look for the cause."; break ;;
              s | S) skip "$second" "No answer was given."; break ;;
            esac
            tries=$((tries + 1))
            [ "$tries" -lt 5 ] || { skip "$second" "No answer was given."; break; }
          done
        fi
      fi
      stop_page
      ;;
    *) skip "$second" "The operator did not want the test page, so nothing proves that the device reaches this Mac." ;;
  esac
fi

# --- 6. The end ---------------------------------------------------------------------------------

title "6. Afterwards"
[ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "$STATE_BEFORE" ]
check $? "Your server was not stopped or restarted during the test"
if in_list whitelist.json; then
  ask "Keep $ACCOUNT on the allowlist, so that you can play? [Y/n]" || KEY=""
  case "$KEY" in
    n | N | no)
      signals_hold
      players remove "$ACCOUNT"
      wait_list no whitelist.json
      check $? "The account was taken off the allowlist, as you asked"
      signals_on
      ;;
    *) pass "The account stays on the allowlist" ;;
  esac
else
  fail "The account is on the allowlist at the end"
fi
finish

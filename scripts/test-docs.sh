#!/bin/bash
# Checks the operator docs (docs/*.md and README.md). Read-only: starts no
# server, needs no Docker and no .env, and changes nothing but its result file.
#
# Usage: scripts/test-docs.sh
#
# - Every relative link points at a file, and every #anchor at a heading.
# - Every "make <target>" in the operator docs (05, 07 to 10) exists in the
#   Makefile. A target planned for a later sub-milestone is SKIP until its code
#   merges.
# - The commands 0.1.0 adds are documented, with NAME= where they need it.
# - The setup, player, health, backup, recovery, security, troubleshooting, and
#   maintenance topics exist.
# - The game version players are told to install matches config/versions.env.
# - No doc tells the operator to turn online mode off or open the bind address.
# - No home folder path or private IP address is written into the operator docs.
#
# Results are printed and saved under tmp/test-results/ (ignored by Git).
# Exit 0: no check failed (SKIP allowed). Exit 1: at least one FAIL.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
RESULT_REL="tmp/test-results/docs-$(date +%Y%m%d-%H%M%S).txt"
mkdir -p tmp/test-results && : >"$RESULT_REL" || exit 1

passes=0 fails=0 skips=0
say() { printf '%s\n' "$*" | tee -a "$RESULT_REL"; }
pass() { passes=$((passes + 1)); say "PASS  $1"; }
fail() { fails=$((fails + 1)); say "FAIL  $1"; }
skip() { skips=$((skips + 1)); say "SKIP  $1"; }

OPS=docs/08-operations.md
SEC=docs/07-security.md
TRB=docs/09-troubleshooting.md
CLI=docs/05-player-clients.md
MNT=docs/10-maintenance.md
# Documented commands whose code may not have merged yet.
PLANNED=" backup backups backup-verify restore-test restore backup-schedule backup-unschedule update players player-add player-remove op-add op-remove health world-claim move-status move-prepare move-out move-in move-abort move-cancel "

# GitHub-style anchors of every heading in a file, ignoring fenced code.
anchors() {
  awk '/^ *```/ { f = !f; next } !f && /^#+ / { sub(/^#+ +/, ""); print tolower($0) }' "$1" |
    sed -e 's/[^a-z0-9 _-]//g' -e 's/ /-/g'
}

say "Docs checks: $(git rev-parse --short HEAD 2>/dev/null || echo 'no commit'), $(date '+%Y-%m-%d %H:%M')"

for file in README.md docs/*.md; do
  bad=""
  for link in $(grep -o ']([^) ]*)' "$file" | sed -e 's/^](//' -e 's/)$//'); do
    case "$link" in http://* | https://* | mailto:*) continue ;; esac
    path=${link%%#*}
    if [ -n "$path" ]; then target="$(dirname "$file")/$path"; else target=$file; fi
    if [ ! -e "$target" ]; then bad="$bad $link"; continue; fi
    case "$link" in
      *.md#* | \#*) anchors "$target" | grep -Fqx -- "${link#*#}" || bad="$bad $link" ;;
    esac
  done
  if [ -z "$bad" ]; then pass "links in $file"; else fail "links in $file:$bad"; fi
done

for target in $(sed 's/`make [a-z-]*\*`//g' "$CLI" "$SEC" "$OPS" "$TRB" "$MNT" | grep -oE '(^ *|`)make [a-z][a-z-]*' | sed 's/.*make //' | sort -u); do
  if grep -q "^$target:" Makefile; then
    pass "make $target exists"
  else
    case "$PLANNED" in
      *" $target "*) skip "make $target: documented, its code has not merged here yet" ;;
      *) fail "make $target is documented but not in the Makefile" ;;
    esac
  fi
done

heading() { # file, heading text
  if grep -Eq "^#+ $2\$" "$1"; then pass "$1 has \"$2\""; else fail "$1 lacks \"$2\""; fi
}
for text in 'make players`' 'make player-add NAME=' 'make player-remove NAME=' 'make op-add NAME=' 'make op-remove NAME=' 'make health`'; do
  if grep -Fq "$text" "$OPS"; then pass "$OPS documents ${text%\`}"; else fail "$OPS does not document ${text%\`}"; fi
done

heading "$CLI" "Join from Java Edition on this Mac"
heading "$CLI" "Install the matching version"
heading "$OPS" "From a fresh clone to the first join"
heading "$OPS" "Players and the allowlist"
heading "$OPS" "Operators"
heading "$OPS" "Check the server's health"
heading "$SEC" "Who can join"
heading "$TRB" "Connection refused"
heading "$TRB" "Not whitelisted"
heading "$TRB" "Version mismatch"
heading "$TRB" "Session and sign-in errors"
heading "$MNT" "Every week"
heading "$MNT" "Every month"
heading "$OPS" "Choose where backups go"
heading "$OPS" "Back up"
heading "$OPS" "Scheduled backups"
heading "$OPS" "Retention"
heading "$OPS" "Recover from a backup"
heading "$OPS" "Back up before every upgrade"
heading "$OPS" "Roll back an upgrade"
heading "$SEC" "What backups leave out"
heading "$TRB" "\`make backup\` fails"
heading "$TRB" "A scheduled backup failed"

pin=$(sed -n 's/^MINECRAFT_VERSION=//p' config/versions.env)
if [ -n "$pin" ] && grep -Fq "release $pin**" "$CLI"; then
  pass "$CLI tells players to install $pin, the pinned Minecraft version"
else
  fail "$CLI does not tell players to install the pinned Minecraft version (${pin:-no pin found})"
fi
other=$(grep -noE '(version|Version|release|is \*\*|a|server) \**2[6-9]\.[0-9]+' "$CLI" "$TRB" | grep -vE "[^0-9.]$pin\$" | tr '\n' ' ')
if [ -z "$other" ]; then pass "no other game version in $CLI and $TRB"; else fail "another game version than $pin at: $other"; fi

# Every mention of online-mode=false must be a "never" rule.
unsafe=$(grep -niE 'online-mode=false|ONLINE_MODE=FALSE|MC_BIND_ADDRESS=0\.0\.0\.0' "$CLI" "$SEC" "$OPS" "$TRB" "$MNT" | grep -vi 'never' | cut -d: -f1,2 | tr '\n' ' ')
if [ -z "$unsafe" ]; then pass "no doc suggests turning online mode off or listening on every address"; else fail "unsafe advice at: $unsafe"; fi

private='/Users/[A-Za-z0-9]|(^|[^0-9.])(192\.168|10\.[0-9]+|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]+\.[0-9]+'
found=$(grep -nE "$private" "$CLI" "$OPS" "$SEC" "$TRB" "$MNT" | cut -d: -f1,2 | tr '\n' ' ')
if [ -z "$found" ]; then
  pass "no home folder path or private IP address in the operator docs"
else
  fail "home folder path or private IP address at: $found"
fi

say ""
say "Summary: $passes passed, $fails failed, $skips skipped"
if [ "$fails" -eq 0 ]; then say "Result: PASS"; else say "Result: FAIL"; fi
echo "Saved to $RESULT_REL"
[ "$fails" -eq 0 ]

#!/bin/bash
# AT-13: no secret, world data, or player identity in Git.
#
# Usage:
#   scripts/test-secrets.sh              scan this repository (about 10 seconds)
#   scripts/test-secrets.sh --self-test  prove that the scan finds what it should,
#                                        in disposable repositories
#
# What is scanned:
#   - every version of every file in every commit of every local and remote
#     branch, tag, and stash, and the text of every commit and tag;
#   - the files as they are now: tracked, and new ones that Git does not ignore.
# What it looks for:
#   - by name: .env, keys, the data and backup folders, world files, archives,
#     player lists, server logs, and the site profile;
#   - by content: Tailscale keys, private keys, tokens of common services,
#     written-out passwords, and packed files under another name;
#   - the real values: the server's current RCON password, TAILSCALE_NAME, and
#     the names and IDs in the live player files. They are read from your .env
#     and data folder, and are only compared.
#
# A finding is reported by rule, file, and commit. The value is NEVER printed or
# saved. Nothing in the repository is changed.
# Not covered: objects that no branch, tag, or stash reaches, and GitHub itself
# (issues, pull request texts, releases).
#
# If it finds a real secret: replace that secret first (a new key or password),
# because a copy may already exist elsewhere. Removing the file is not enough.
#
# Results: printed and saved under tmp/test-results/secrets-<time>.txt.
# Exit code: 0 PASS, 1 FAIL, 2 usage error or the scan could not run.
# Must run on the stock macOS /bin/bash 3.2. Uses only git and perl.

set -u
export LC_ALL=C

usage() { sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//'; }

SELF=0
case "$#:${1:-}" in
  0:) ;;
  1:--self-test) SELF=1 ;;
  1:-h | 1:--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || { echo "error: this is not a Git repository." >&2; exit 2; }

NAME=secrets
[ "$SELF" -eq 0 ] || NAME=secrets-self-test
RESULT_REL="tmp/test-results/$NAME-$(date '+%Y%m%d-%H%M%S').txt"
git check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2; exit 2; }
mkdir -p "$ROOT/tmp/test-results" || exit 2
T=$(mktemp -d "$ROOT/tmp/secrets.XXXXXX") || exit 2
trap 'rm -rf "${T:?}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
RESULT="$ROOT/$RESULT_REL"
: >"$RESULT"

N_PASS=0 N_FAIL=0 N_SKIP=0
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; }
skip() { N_SKIP=$((N_SKIP + 1)); say "  SKIP  $1"; [ -z "${2:-}" ] || say "        $2"; }
finish() {
  say ""
  say "Summary: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped"
  if [ "$N_FAIL" -gt 0 ]; then say "Result: FAIL"; else say "Result: PASS"; fi
  say "Saved: $RESULT_REL"
  [ "$N_FAIL" -eq 0 ]
  exit $?
}

# --- The scanner ------------------------------------------------------------------

# Reads: OBJECTS ("id path" lines), PATHS ("commit<TAB>path" lines), FILES (NUL
# separated), KNOWN ("rule<TAB>value" lines). Prints "rule<TAB>where<TAB>path",
# where is an object ID, "c:<commit>", or "now". Never prints a value.
cat >"$T/scan.pl" <<'PERL'
use strict; use warnings;
my ($objects, $paths, $files, $known) = @ARGV;
my (%seen, @known, %path_of);
sub slurp { local $/; open(my $h, '<:raw', $_[0]) or return undef; my $x = <$h>; $x // '' }
for (split /\n/, slurp($known) // '') {
  my ($rule, $v) = split /\t/, $_, 2;
  next unless defined $v && length $v >= 3;
  my $q = quotemeta $v;
  push @known, [$rule, qr/(?<![A-Za-z0-9_])$q(?![A-Za-z0-9_])/i];
}
sub hit {
  my ($rule, $where, $path) = @_;
  # A file name can itself hold a player's name or ID.
  $path =~ s/[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}/<id>/gi;
  $path =~ s/$_->[1]/<name>/g for @known;
  $path =~ s/[\x00-\x1f\x7f]/?/g;
  print "$rule\t$where\t$path\n" unless $seen{"$rule\t$where\t$path"}++;
}
sub by_name {
  my ($p, $where) = @_;
  my ($base) = $p =~ m{([^/]*)$};
  hit('env-file', $where, $p) if $base =~ /^\.env(?:[.~].*)?$/ && $base ne '.env.example';
  hit('key-file', $where, $p) if $base =~ /\.(?:pem|p12|pfx|keystore|jks)$/i || $base =~ /^(?:key\..+|id_(?:rsa|dsa|ecdsa|ed25519))$/ || $base =~ /^\.rcon-cli/;
  hit('world-data', $where, $p) if $p =~ m{^(?:runtime|data)/} || $base =~ /\.(?:mca|mcr|dat|dat_old|nbt|schem)$/i || $base eq 'server.properties';
  hit('backup', $where, $p) if $p =~ m{^backups/} || $base =~ /\.(?:tar|tgz|tar\.\w+|zip|7z|gz|sha256|partial)$/i;
  hit('player-list', $where, $p) if $base =~ /^(?:whitelist|ops|usercache|banned-players|banned-ips)\.json$/i;
  hit('log-or-profile', $where, $p) if $base =~ /\.log$/i || $p =~ m{(?:^|/)site-profile(?:-[0-9-]+)?\.md$};
  $p =~ $_->[1] and hit($_->[0], $where, $p) for @known;
}
my $sample = qr/example|sample|placeholder|sentinel|changeme|your[-_]|redacted|x{6}|0{8}|\.\.\.|from-the-shell/i;
sub by_content {
  my ($t, $where, $p) = @_;
  while ($t =~ /(?<![A-Za-z0-9])(tskey-[A-Za-z0-9-]{12,})/g) { my $v = $1; hit('tailscale-key', $where, $p) if $v !~ $sample && $v =~ /[0-9]/ }
  # A header alone is documentation; a key has data after it.
  hit('private-key', $where, $p) if $t =~ /-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----(?:\\n|\s)+(?:[A-Za-z-]+: [^\n]*\s+)*[A-Za-z0-9+\/=]{32,}/;
  while ($t =~ /(?<![A-Za-z0-9])((?:gh[pousr]_|github_pat_|glpat-|sk-ant-|sk-proj-|xox[abpr]-|AKIA|ASIA|AIza)[A-Za-z0-9_-]{16,})/g) { my $v = $1; hit('service-token', $where, $p) if $v !~ $sample }
  while ($t =~ /^[ \t"'#+-]*(?:export[ \t]+)?(?:rcon[._-]?password|management-server-secret|password|passwd)"?[ \t]*[=:][ \t]*["']?([A-Za-z0-9+\/_=.-]{10,})["']?,?[ \t\r]*$/gim) { my $v = $1; hit('password', $where, $p) if $v !~ $sample }
  hit('packed-file', $where, $p) if $t =~ /^(?:\x1f\x8b|PK\x03\x04|BZh[1-9]|\xfd7zXZ|\x28\xb5\x2f\xfd)/;
  $t =~ $_->[1] and hit($_->[0], $where, $p) for @known;
}
# Every version of every file, and the texts of commits and tags.
for (split /\n/, slurp($objects) // '') { my ($id, $p) = split / /, $_, 2; $path_of{$id} //= $p // '' }
open(my $in, '-|', "cut -d' ' -f1 <'$objects' | git cat-file --batch") or die;
binmode $in;
my ($n, %count) = (0);
while (my $head = <$in>) {
  my ($id, $type, $size) = $head =~ /^(\S+) (\S+)(?: (\d+))?$/ or die "unreadable object list\n";
  die "missing object\n" if $type eq 'missing' || !defined $size;
  my $got = read($in, my $body, $size + 1);
  die "short read\n" unless defined $got && $got == $size + 1;
  chop $body;
  $count{$type}++;
  if ($type eq 'blob') { by_content($body, $id, $path_of{$id}) }
  elsif ($type ne 'tree') { $body =~ s/\A.*?\n\n//s; by_content($body, "c:" . substr($id, 0, 7), "(the text of the $type)") }
}
close $in or die "git cat-file failed\n";
for (split /\n/, slurp($paths) // '') { my ($c, $p) = split /\t/, $_, 2; by_name($p, "c:$c") }
for my $p (split /\0/, slurp($files) // '') {
  by_name($p, 'now');
  next if -l $p || !-f $p;
  my $t = slurp($p) // do { hit('unreadable', 'now', $p); next };
  by_content($t, 'now', $p);
}
print "#\t", $count{commit} // 0, "\t", $count{blob} // 0, "\n";
PERL

# known_values: "rule<TAB>value" lines for the real secrets and players.
known_values() {
  local env="$MAIN/.env" data v
  # The settings folder, unless the main checkout is still on 0.0.3 or older.
  # shellcheck source=lib/settings.sh
  if [ -f "$MAIN/scripts/lib/settings.sh" ]; then
    . "$MAIN/scripts/lib/settings.sh"
    env=$SETTINGS_ENV
  fi
  [ -r "$env" ] || return 0
  v=$(sed -n 's/^TAILSCALE_NAME=//p' "$env" | tail -1 | tr -d "\r\"'")
  [ -z "$v" ] || printf 'tailscale-name\t%s\n' "$v"
  data=$(sed -n 's/^MC_DATA_DIR=//p' "$env" | tail -1 | tr -d "\r\"'")
  case "$data" in '') return 0 ;; /*) ;; *) data="$MAIN/${data#./}" ;; esac
  [ -d "$data" ] || return 0
  echo found >"$T/data-found"
  { sed -n 's/^password[=:][[:space:]]*//p' "$data/.rcon-cli.env" "$data/.rcon-cli.yaml"
    sed -n 's/^rcon\.password=//p' "$data/server.properties"; } 2>/dev/null |
    tr -d "\r\"'" | sort -u | awk 'length($0) >= 8 { print "rcon-password\t" $0 }'
  perl -MJSON::PP -e '
    for my $f (@ARGV) {
      -e $f or next;
      local $/; open(my $h, "<", $f) or exit 1;
      my $l = eval { decode_json(<$h>) }; ref $l eq "ARRAY" or exit 1;
      for (@$l) {
        my ($n, $u) = @$_{"name", "uuid"};
        print "player-name\t$n\n" if defined $n && $n =~ /^[.*]?[A-Za-z0-9_ ]{3,}$/;
        next unless defined $u && $u =~ /^[0-9a-f-]{32,36}$/i;
        print "player-id\t$u\n"; (my $s = $u) =~ s/-//g; print "player-id\t$s\n";
        print "player-ip\t$_->{ip}\n" if defined $_->{ip};
      }
    }' "$data/whitelist.json" "$data/ops.json" "$data/usercache.json" "$data/banned-players.json" ||
    echo bad >"$T/players-bad"
}

RULES="env-file:No .env file
key-file:No key or RCON file
world-data:No data folder, world file, or server.properties
backup:No backup or archive
player-list:No player list
log-or-profile:No server log or site profile
packed-file:No packed file under another name
tailscale-key:No Tailscale key
private-key:No private key
service-token:No token of a common service
password:No written-out password
rcon-password:Not the server's current RCON password
tailscale-name:Not this Mac's Tailscale name
player-name:No name from the live player files
player-id:No account ID from the live player files
unreadable:Every current file could be read"

scan() {
  local commits blobs rule title id where path at n public name
  say "Scan for secrets and player data (AT-13): $(git rev-parse --abbrev-ref HEAD) at $(git rev-parse --short HEAD), $(date '+%Y-%m-%d %H:%M %Z')"
  if [ "$(git rev-parse --is-shallow-repository)" != false ]; then
    fail "The full Git history is here" "This is a shallow clone. Run 'git fetch --unshallow', then try again."
    return
  fi
  (umask 077; known_values >"$T/known.all")
  # A player named like the Git account: every commit shows that name anyway.
  public=$( { git log --all --format='%an%n%cn'; git config --get-regexp '^remote\..*\.url$' | sed -E 's#.*[:/]([^/]+)/[^/]+$#\1#'; } | tr -d ' ' | tr 'A-Z' 'a-z' | sort -u)
  (
    umask 077
    : >"$T/known"
    while IFS=$'\t' read -r rule name; do
      if [ "$rule" = player-name ] && printf '%s\n' "$public" | grep -qxF -- "$(printf '%s' "$name" | tr -d ' ' | tr 'A-Z' 'a-z')"; then
        echo 1 >"$T/public-name"
      else
        printf '%s\t%s\n' "$rule" "$name" >>"$T/known"
      fi
    done <"$T/known.all"
  )
  git rev-list --objects --all >"$T/objects" &&
    git -c core.quotepath=off log --all --root -m --no-renames --format='@%h' --name-only |
    awk '/^@[0-9a-f]+$/ { c = substr($0, 2); next } NF { print c "\t" $0 }' >"$T/paths" &&
    git ls-files -z -c -o --exclude-standard >"$T/files" &&
    perl "$T/scan.pl" "$T/objects" "$T/paths" "$T/files" "$T/known" >"$T/hits" 2>"$T/err"
  if [ $? -ne 0 ] || ! grep -q '^#' "$T/hits"; then
    fail "The scan ran to the end" "$(head -1 "$T/err")"
    return
  fi
  commits=$(sed -n 's/^#	\([0-9]*\)	.*/\1/p' "$T/hits")
  blobs=$(sed -n 's/^#	[0-9]*	//p' "$T/hits")
  say "Scanned: $commits commits, $blobs file versions, $(tr -cd '\0' <"$T/files" | wc -c | tr -d ' ') current files"
  say ""
  while IFS=: read -r rule title; do
    case "$rule" in
      rcon-password | player-name | player-id)
        if [ ! -e "$T/data-found" ]; then
          skip "$title" "There is no .env with a data folder to compare with."
          continue
        fi
        ;;
      tailscale-name) grep -q '^tailscale-name' "$T/known" || continue ;;
    esac
    n=$(grep -c "^$rule	" "$T/hits")
    if [ "$rule" = player-id ] && [ -e "$T/players-bad" ]; then
      fail "The live player files can be read"
    fi
    if [ "$n" -eq 0 ]; then
      case "$rule" in
        player-name) title="$title ($(grep '^player-name' "$T/known.all" | sort -u | wc -l | tr -d ' ') to look for)" ;;
      esac
      pass "$title"
      continue
    fi
    fail "$title: found in $(grep "^$rule	" "$T/hits" | cut -f3 | sort -u | wc -l | tr -d ' ') place(s)"
    # One line per file: the oldest commit that has it, and whether it is there now.
    grep "^$rule	" "$T/hits" | cut -f3 | sort -u | head -20 | while IFS= read -r path; do
      at=$(awk -F'\t' -v r="$rule" -v p="$path" '$1 == r && $3 == p && $2 != "now" { print $2 }' "$T/hits" | tail -1)
      case "$at" in
        c:*) at="commit ${at#c:}" ;;
        ?*) id=$(git log --all -m --format=%h --find-object="$at" | tail -1); at="commit ${id:-unknown}" ;;
      esac
      where=""
      ! awk -F'\t' -v r="$rule" -v p="$path" '$1 == r && $3 == p && $2 == "now" { f = 1 } END { exit !f }' "$T/hits" || where="in the current files"
      say "        $rule: $path (${at:+since $at}${at:+${where:+, }}$where$([ -n "$where" ] || printf ', only in the history'))"
    done
  done <<LIST
$RULES
LIST
  if [ -e "$T/public-name" ]; then
    say "  WARN  A player is named like this repository's Git account. That name is public in every commit, so it was not searched for."
  fi
}

if [ "$SELF" -eq 0 ]; then
  scan
  finish
fi

# --- Self-test ----------------------------------------------------------------------

# Values are put together here, so this file holds none of the patterns itself.
A24=Ab3dE5gH7jK9mN2pQ4rS6tU8
B64=MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7
P_TS="tskey""-auth-k${A24}CNTRL-$A24"
P_GH="gh""p_$A24$A24"
P_RCON="live$A24"
P_NAME="Zq_""Player9"
P_LOW="zq_""player9"
P_ID="0b1c2d3e""-4f50-4162-8374-95a6b7c8d9e0"
KEY_HEAD="-----BEGIN ""PRIVATE KEY-----"

g() { git -c user.name=tester -c user.email=tester@localhost -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
make_repo() { # make_repo DIR: a clean repository with documentation examples
  mkdir -p "$1/scripts" "$1/docs" "$1/runtime/data" && cd "$1" || return 1
  git init -q -b main . || return 1
  cp "$ROOT/scripts/test-secrets.sh" scripts/
  printf '.env\nruntime/\ntmp/\n' >.gitignore
  {
    printf 'Create a key; it looks like `tskey''-auth-...` or tskey''-auth-xxxxxxxxxxxx-EXAMPLE.\n'
    printf 'Never commit `.env`, `whitelist.json`, `key.pem`, or `%s`.\n' "$KEY_HEAD"
    printf 'RCON_PASSWORD=your-password-here\nrcon.password=<generated>\nmake player-add NAME=<name>\n'
    printf 'ID 11111111-1111-4111-8111-111111111111 belongs to nobody. Zq_Player99 is another name.\n'
  } >docs/a.md
  printf 'MC_DATA_DIR=./runtime/data\n' >.env.example
  printf 'MC_DATA_DIR=./runtime/data\nTAILSCALE_NAME=\n' >.env
  printf 'password=%s\n' "$P_RCON" >runtime/data/.rcon-cli.env
  printf '[{"uuid":"%s","name":"%s"}]' "$P_ID" "$P_NAME" >runtime/data/whitelist.json
  g add -A && g commit -qm first
}
OUT="" RC=0
run_scan() { OUT=$(./scripts/test-secrets.sh 2>&1); RC=$?; cat tmp/test-results/*.txt >>"$T/all-saved" 2>/dev/null; printf '%s\n' "$OUT" >>"$T/all-saved"; }

case_no=0
# planted NAME RULE WHERE COMMAND: a fresh repository, COMMAND plants, RULE must hit.
planted() {
  case_no=$((case_no + 1))
  (
    make_repo "$T/r$case_no" >/dev/null 2>&1 || exit 9
    eval "$4" >/dev/null 2>&1 || exit 8
    run_scan
    [ "$RC" -eq 1 ] || exit 7
    printf '%s\n' "$OUT" | grep "^        $2: " | grep -qF -- "$3" || exit 6
  )
  case $? in
    0) pass "$1" ;;
    7) fail "$1" "The scan did not fail." ;;
    6) fail "$1" "The scan did not name the rule $2 and '$3'." ;;
    *) fail "$1" "The case could not be set up." ;;
  esac
}
commit='g add -A -f && g commit -qm more'

say "Self-test of the scan for secrets, in disposable repositories"
say ""
(make_repo "$T/clean" >/dev/null 2>&1 && run_scan; [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -q '1 to look for')
if [ $? -eq 0 ]; then pass "Documentation examples give no false alarm"; else fail "Documentation examples give no false alarm"; fi
planted "A Tailscale key in a file" tailscale-key "docs/b.md (since commit" "echo '$P_TS' >docs/b.md; $commit"
planted "A Tailscale key removed in a later commit" tailscale-key "only in the history" "echo '$P_TS' >docs/b.md; $commit; rm docs/b.md; $commit"
planted "A key on another branch" tailscale-key "docs/b.md" "g checkout -qb side; echo '$P_TS' >docs/b.md; $commit; g checkout -q main"
planted "A key that only a tag reaches" tailscale-key "docs/b.md" "g checkout -qb side; echo '$P_TS' >docs/b.md; $commit; g tag t1; g checkout -q main; g branch -D side"
planted "A key in a stash" tailscale-key "docs/a.md" "echo '$P_TS' >>docs/a.md; g stash"
planted "A key in a commit message" tailscale-key "the text of the commit" "g commit --allow-empty -qm 'use $P_TS'"
planted "A key that is not committed yet" tailscale-key "in the current files" "echo '$P_TS' >>docs/a.md"
planted "A private key inside another file" private-key "docs/c.txt" "printf '%s\n%s\n' '$KEY_HEAD' '$B64' >docs/c.txt; $commit"
planted "A Floodgate key file" key-file "plugins/floodgate/key.pem" "mkdir -p plugins/floodgate; echo x >plugins/floodgate/key.pem; $commit"
planted "A service token" service-token "docs/b.md" "echo '$P_GH' >docs/b.md; $commit"
planted "A committed .env, removed later" env-file ".env (since commit" "$commit; g rm -q --cached .env; g commit -qm gone"
planted "A copy of .env under another name" env-file "old/.env.bak" "mkdir old; cp .env old/.env.bak; $commit"
planted "World data" world-data "world/region/r.0.0.mca" "mkdir -p world/region; echo x >world/region/r.0.0.mca; $commit"
planted "A backup" backup "mcms-1.tar.gz" "echo x >mcms-1.tar.gz; $commit"
planted "A packed file under another name" packed-file "docs/pic.bin" "echo x | gzip >docs/pic.bin; $commit"
planted "A player list" player-list "copy/ops.json" "mkdir copy; echo '[]' >copy/ops.json; $commit"
planted "A written-out password" password "docs/b.md" "echo 'rcon.password=$A24' >docs/b.md; $commit"
planted "The server's real RCON password, in a sentence" rcon-password "docs/b.md" "echo 'I used $P_RCON today' >docs/b.md; $commit"
planted "A real player's name, in any letter case" player-name "docs/b.md" "echo 'ask $P_LOW first' >docs/b.md; $commit"
planted "A real player's ID without dashes" player-id "docs/b.md" "echo '$P_ID' | tr -d - >docs/b.md; $commit"
planted "A real player's ID as a file name is not shown" player-id "docs/<id>.txt" "echo x >docs/$P_ID.txt; $commit"
planted "A site profile at the top" log-or-profile "site-profile.md" "echo x >site-profile.md; $commit"
(
  make_repo "$T/folder" >/dev/null 2>&1 || exit 1
  # As from 0.1.0: the settings are outside the repository.
  mkdir -p scripts/lib "$T/folder-settings" && cp "$ROOT/scripts/lib/settings.sh" scripts/lib/ || exit 1
  printf 'MC_DATA_DIR=%s\n' "$T/folder/runtime/data" >"$T/folder-settings/.env" && rm .env || exit 1
  echo "I used $P_RCON today" >docs/b.md
  export MC_CONFIG_DIR="$T/folder-settings"
  run_scan
  [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -q '^        rcon-password: docs/b.md'
)
if [ $? -eq 0 ]; then pass "The real values are found through the settings folder"; else fail "The real values are found through the settings folder"; fi
(
  make_repo "$T/public" >/dev/null 2>&1 || exit 1
  git -c user.name="$P_NAME" -c user.email=t@localhost commit -q --allow-empty -m "by $P_NAME"
  run_scan
  [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -q 'WARN  A player is named like'
)
if [ $? -eq 0 ]; then pass "A player named like the Git account is a warning"; else fail "A player named like the Git account is a warning"; fi
bad=0
for v in "$P_TS" "$P_GH" "$P_RCON" "$P_NAME" "$P_LOW" "$P_ID" "$(printf '%s' "$P_ID" | tr -d -)" "$B64" "$A24"; do
  ! grep -qF -- "$v" "$T/all-saved" || bad=1
done
if [ "$bad" -eq 0 ] && [ -s "$T/all-saved" ]; then pass "No planted value was printed or saved"; else fail "No planted value was printed or saved"; fi
cd "$ROOT" || exit 2
finish

#!/bin/bash
# Tests for scripts/backup.sh: what a backup holds and leaves out, the backup
# folder checks, retention, and world saving while a server runs.
#
# Usage:
#   scripts/test-backup.sh             everything
#   scripts/test-backup.sh --no-boot   without the part that boots a server
#
# Everything runs in a temporary copy of the repository under tmp/, with its
# own Compose project name, a throwaway .env, and its own data and backup
# folders. Two small disk images are mounted inside that folder, to stand in
# for a full and a read-only drive, and removed again. Your data folder, your
# backup folder, and your server's container are never touched.
#
# The last part boots a real Paper server in the copy (disposable world,
# 127.0.0.1 only). It is skipped unless MINECRAFT_EULA=TRUE is in the .env of
# this checkout, or of the main checkout when this is a Git worktree. That one
# line is the only thing read from your .env. It is also skipped while
# something uses port 25565. The first boot downloads the server files from
# Mojang and Paper.
#
# Needs Docker Desktop running and the pinned image already present (nothing
# is pulled). Must run on the stock macOS /bin/bash 3.2.
# Results are printed and saved under tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
BOOT=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-boot) BOOT=0 ;;
  *) echo "Usage: scripts/test-backup.sh [--no-boot]" >&2; exit 2 ;;
esac
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-bk-$$"
RESULT_REL="tmp/test-results/backup-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
SENTINEL=backup-test-sentinel-value

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT LABEL BACKUP

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/backup-test.XXXXXX") || exit 1
WORK="$T/repo"
# Your real settings file, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_ENV=$SETTINGS_ENV
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
DATA="$WORK/runtime/data"
DEST="$WORK/runtime/backups"
SHIMS="$T/shims"
SECRET="$T/secret"

PASSED=0
FAILED=0
SKIPPED=0
OUT=""
RC=0
: >"$RESULT"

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
  if [ -d "$WORK" ]; then
    (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  fi
  for m in full small readonly; do
    [ ! -d "$T/mnt-$m" ] || hdiutil detach -force "$T/mnt-$m" >/dev/null 2>&1
  done
  chmod -R u+w "${T:?}" 2>/dev/null
  rm -rf "${T:?}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# bk ARGS...: backup.sh in the copy. Sets OUT and RC.
bk() {
  OUT=$(cd "$WORK" && ./scripts/backup.sh "$@" 2>&1)
  RC=$?
}

expect() { # expect NAME WANT_RC PATTERN
  if [ "$RC" -ne "$2" ]; then
    fail "$1" "exit code $RC, expected $2. Output: $(printf '%s' "$OUT" | grep -E 'FAIL|error' | head -2 | tr '\n' ' ')"
  elif ! printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    fail "$1" "output lacks /$3/. Output: $(printf '%s' "$OUT" | grep -E 'FAIL|WARN' | head -2 | tr '\n' ' ')"
  elif printf '%s\n' "$OUT" | grep -qF "$SENTINEL"; then
    fail "$1" "the output shows a secret value"
  else
    pass "$1"
  fi
}

set_env() {
  local tmp="$SETTINGS/.env.tmp"
  grep -v "^$1=" "$SETTINGS/.env" >"$tmp"
  printf '%s=%s\n' "$1" "$2" >>"$tmp"
  mv "$tmp" "$SETTINGS/.env"
  chmod 600 "$SETTINGS/.env"
}

set_role() { printf '| Mac role | %s |\n' "$1" >"$SETTINGS/site-profile.md"; }

tree_sum() { (cd "$1" && find . -print | sort && find . -type f -exec shasum {} + | sort) | shasum | cut -c1-40; }
newest() { find "$DEST" -maxdepth 1 -name 'mcms-*.tar.gz' -print | sort | tail -1; }
count_in() { find "$1" -maxdepth 1 -type f -name "$2" -print | wc -l | tr -d ' '; }
real_containers() { docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$REAL_PROJECT" 2>/dev/null | sort | tr '\n' ' '; }
test_container() { docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$TEST_PROJECT" 2>/dev/null | head -1; }

# No unfinished archive, staging folder, or lock may stay behind.
no_leftovers() {
  [ -z "$(find "$1" -maxdepth 1 -name '*.partial' -print 2>/dev/null)" ] &&
    [ -z "$(find "$1" -maxdepth 1 -name '.mcms-write-test*' -print 2>/dev/null)" ] &&
    [ -z "$(find "$WORK/runtime" -maxdepth 1 \( -name '.backup-staging.*' -o -name '.backup-verify.*' \) -print)" ] &&
    [ ! -e "$SETTINGS/.backup-lock" ]
}

# A data folder like a real one, with a secret planted everywhere one could be.
make_data() {
  rm -rf "${DATA:?}"
  mkdir -p "$DATA/world/dimensions/minecraft/overworld/region" "$DATA/world/datapacks" "$DATA/config" \
    "$DATA/plugins/floodgate/sub" "$DATA/plugins/Geyser-Spigot" "$DATA/logs" "$DATA/libraries/x" "$DATA/versions/26.3" "$DATA/cache"
  printf 'test level data\n' >"$DATA/world/level.dat"
  head -c 300000 /dev/urandom >"$DATA/world/dimensions/minecraft/overworld/region/r.0.0.mca"
  printf 'x\n' >"$DATA/world/file with spaces é.txt"
  {
    printf '#Minecraft server properties\nlevel-name=world\nrcon.port=25575\n'
    printf 'rcon.password=%s\nmanagement-server-secret=%s\nmotd=A server\n' "$SENTINEL" "$SENTINEL"
  } >"$DATA/server.properties"
  printf 'password=%s\n' "$SENTINEL" >"$DATA/.rcon-cli.env"
  printf 'password: %s\n' "$SENTINEL" >"$DATA/.rcon-cli.yaml"
  printf '%s\n' "$SENTINEL" >"$DATA/plugins/floodgate/key.pem"
  printf '%s\n' "$SENTINEL" >"$DATA/plugins/floodgate/sub/key.bin"
  printf '%s\n' "$SENTINEL" >"$DATA/plugins/Geyser-Spigot/Key.pem"
  printf 'SECRET=%s\n' "$SENTINEL" >"$DATA/plugins/.env"
  printf 'a: 1\n' >"$DATA/plugins/floodgate/config.yml"
  printf 'jar\n' >"$DATA/plugins/Test.jar"
  printf 'eula=true\n' >"$DATA/eula.txt"
  printf 'a: 1\n' >"$DATA/config/paper-global.yml"
  for f in whitelist ops banned-players banned-ips usercache; do printf '[]\n' >"$DATA/$f.json"; done
  for f in bukkit spigot commands; do printf 'a: 1\n' >"$DATA/$f.yml"; done
  printf 'latest\n' >"$DATA/logs/latest.log"
  printf 'old\n' >"$DATA/logs/2026-12-01-1.log.gz"
  printf 'jar\n' >"$DATA/paper-26.3-273.jar"
  printf 'x\n' >"$DATA/libraries/x/lib.jar"
}

fresh_dest() {
  rm -rf "${DEST:?}"
  mkdir -p "$DEST"
  set_env MC_BACKUP_DIR ./runtime/backups
}

say "Backup checks (scripts/backup.sh), $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
say "Uncommitted changes included: $(git -C "$ROOT" status --porcelain -- scripts Makefile compose.yaml compose.minecraft.yaml | wc -l | tr -d ' ') file(s)"
say "Test project: $TEST_PROJECT"
say ""

IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$ROOT/config/versions.env")
if ! docker info >/dev/null 2>&1; then
  skip "All checks" "Docker is not running. Start Docker Desktop and run again."
  say "Result: INCOMPLETE"
  exit 1
fi
REAL_BEFORE=$(real_containers)

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$WORK/runtime" "$SHIMS" || exit 1
cp "$ROOT/Makefile" "$ROOT/.env.example" "$ROOT/.gitignore" "$ROOT/VERSION" "$ROOT/compose.minecraft.yaml" "$WORK/" || exit 1
cp "$ROOT/config/versions.env" "$WORK/config/" || exit 1
cp "$ROOT/scripts/server.sh" "$ROOT/scripts/backup.sh" "$WORK/scripts/" || exit 1
cp "$ROOT/scripts/lib/"*.sh "$WORK/scripts/lib/" || exit 1
sed "s/^name: .*/name: $TEST_PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
# Preflight has its own tests ("make test"). Here it always passes when the
# start gate runs it, and is the real one when backup.sh reads the Mac role.
cp "$ROOT/scripts/preflight.sh" "$WORK/scripts/preflight-real.sh" || exit 1
cat >"$WORK/scripts/preflight.sh" <<'STUB'
#!/bin/bash
if [ "${BASH_SOURCE[0]}" = "$0" ]; then echo "stand-in preflight"; exit 0; fi
. "$(dirname "${BASH_SOURCE[0]}")/preflight-real.sh"
STUB
chmod +x "$WORK/scripts/"*.sh
cp "$ROOT/.env.example" "$SETTINGS/.env"
set_env MC_DATA_DIR ./runtime/data
set_env MC_HEAP_SIZE 2G
set_role development
test_record "$WORK" active || exit 1
if ! grep -qx "name: $TEST_PROJECT" "$WORK/compose.yaml"; then
  fail "The copy has its own project name" "Nothing else was run."
  exit 1
fi

# --- Contents ---------------------------------------------------------------

say "What a backup holds (server stopped)"
make_data
fresh_dest
before=$(tree_sum "$DATA")
OUT=$(cd "$WORK" && make backup 2>&1)
RC=$?
expect "make backup works with the server stopped" 0 '^saved: ./runtime/backups/mcms-[0-9]{8}-[0-9]{6}-manual.tar.gz'
[ "$(tree_sum "$DATA")" = "$before" ]
check $? "The live data folder is unchanged, passwords included"
no_leftovers "$DEST"
check $? "No unfinished archive, staging folder, or lock is left"
A=$(newest)
# Never an empty name: tar would read from the terminal.
[ -n "$A" ] || A="$T/no-backup-was-written.tar.gz"
X="$T/unpacked"
mkdir "$X"
[ -n "$A" ] && tar -xf "$A" -C "$X" 2>/dev/null
(cd "$DEST" && shasum -a 256 -c "${A##*/}.sha256" >/dev/null 2>&1)
check $? "The .sha256 file works with plain 'shasum -a 256 -c'"
(cd "$X" && sed '1,/^files:$/d' manifest.txt | shasum -a 256 -c >/dev/null 2>&1)
check $? "Every file matches its checksum in the manifest"
bad=""
for f in world/level.dat world/datapacks "world/file with spaces é.txt" world/dimensions/minecraft/overworld/region/r.0.0.mca \
  server.properties whitelist.json ops.json banned-players.json banned-ips.json usercache.json bukkit.yml spigot.yml \
  commands.yml config/paper-global.yml plugins/Test.jar plugins/floodgate/config.yml logs/latest.log; do
  [ -e "$X/data/$f" ] || bad="$bad $f"
done
[ -z "$bad" ]
check $? "World, settings, player lists, plugins, and the latest log are in it" "Missing:$bad"
bad=$(cd "$X" && find . \( -name '.rcon-cli*' -o -name eula.txt -o -iname 'key.*' -o -name '.env' -o -name 'paper-*.jar' \
  -o -name libraries -o -name versions -o -name cache -o -name '*.log.gz' -o -name '._*' \) -print)
[ -z "$bad" ]
check $? "No RCON files, EULA, Floodgate key, .env, server files, or old logs are in it" "Found: $(printf '%s' "$bad" | tr '\n' ' ')"
! grep -rqF "$SENTINEL" "$X"
check $? "The planted password and key appear nowhere in it"
grep -qx 'rcon.password=' "$X/data/server.properties" && grep -qx 'management-server-secret=' "$X/data/server.properties" &&
  grep -qx 'motd=A server' "$X/data/server.properties" && grep -qx 'rcon.port=25575' "$X/data/server.properties"
check $? "server.properties has blank passwords and is otherwise unchanged"
bad=""
while IFS= read -r line; do
  grep -qxF "$line" "$X/manifest.txt" || bad="$bad ${line%%=*}"
done <<EOT
$(grep -E '^[A-Z_]+=' "$ROOT/config/versions.env")
format=1
label=manual
world=world
role=development
server_state=stopped
EOT
[ -z "$bad" ]
check $? "The manifest has the version pins, label, and role" "Missing or different:$bad"
[ "$(grep -c '^world_id=' "$X/manifest.txt")" = 1 ] && grep -qx "world_id=$TEST_WORLD_ID" "$X/manifest.txt"
check $? "The manifest names the world by its ID"
! tar -tvf "$A" </dev/null | grep -qF "$(id -un)" && ! grep -qiF "$(scutil --get LocalHostName 2>/dev/null || hostname -s)" "$X/manifest.txt"
check $? "Neither your account name nor this Mac's name is in the archive"
[ "$(stat -f %Lp "$A")" = 600 ]
check $? "Only your account can read the archive"

OUT=$(cd "$WORK" && make backups 2>&1)
RC=$?
expect "make backups lists it with its checksum result" 0 'manual .*checksum OK'
printf '%s\n' "$OUT" | grep -q 'Minecraft 26.*, Paper .*recent,daily,weekly,monthly'
check $? "  ... and its versions and retention tiers"
OUT=$(cd "$WORK" && make backup-verify BACKUP="${A##*/}" 2>&1)
RC=$?
expect "make backup-verify checks it by file name" 0 '^verified: '
bk verify "$A"
expect "backup-verify accepts a full path" 0 '^verified: '
no_leftovers "$DEST"
check $? "  ... and leaves nothing behind"

say ""
say "Damaged and unexpected archives"
cp "$A" "$T/good.tar.gz"
cp "$A.sha256" "$T/good.sha256"
printf 'X' | dd of="$A" bs=1 seek=2000 conv=notrunc 2>/dev/null
bk verify "${A##*/}"
expect "backup-verify refuses a damaged archive" 1 'does not match its checksum'
bk list
expect "make backups reports the damage and exits nonzero" 1 'CHECKSUM FAILED'
cp "$T/good.tar.gz" "$A"
rm -f "${A:?}.sha256"
bk verify "${A##*/}"
expect "backup-verify refuses an archive without its checksum file" 1 'no checksum file'
cp "$T/good.sha256" "$A.sha256"

# repack NAME: archives $T/evil under the good name with a matching checksum.
repack() {
  (cd "$T/evil" && COPYFILE_DISABLE=1 tar -czf "$A" manifest.txt data)
  printf '%s  %s\n' "$(shasum -a 256 "$A" | cut -c1-64)" "${A##*/}" >"$A.sha256"
  bk verify "${A##*/}"
}
rm -rf "${T:?}/evil" && cp -R "$X" "$T/evil"
printf 'x\n' >"$T/evil/data/extra.txt"
repack
expect "A file the manifest does not list is refused" 1 'not the ones the manifest lists'
rm -rf "${T:?}/evil" && cp -R "$X" "$T/evil"
printf 'changed\n' >"$T/evil/data/ops.json"
repack
expect "A file changed after the backup is refused" 1 'does not match its checksum in the manifest'
rm -rf "${T:?}/evil" && cp -R "$X" "$T/evil"
ln -s /etc/hosts "$T/evil/data/link"
repack
expect "An archive with a symbolic link is refused" 1 'a link'
rm -rf "${T:?}/evil" && cp -R "$X" "$T/evil"
printf 'x\n' >"$T/evil/data/plugins/floodgate/key.pem"
(cd "$T/evil" && shasum -a 256 data/plugins/floodgate/key.pem >>manifest.txt)
repack
expect "An archive with a Floodgate key is refused" 1 'secret file'

say ""
say "Refusals"
fresh_dest
printf 'rcon %s\n' "$SENTINEL" >>"$DATA/logs/latest.log"
bk backup
expect "A password in another file stops the backup, and only the file is named" 1 'password appears in data/logs/latest.log'
[ "$(count_in "$DEST" '*')" = 0 ] && no_leftovers "$DEST"
check $? "  ... and nothing was written"
printf 'latest\n' >"$DATA/logs/latest.log"
bk backup '../evil'
expect "A label with a path in it is refused" 2 'label may hold'
ln -s /etc/hosts "$DATA/plugins/link"
bk backup
expect "A link in the data folder is reported" 0 'WARN .*1 link'
! tar -tf "$(newest)" </dev/null | grep -q plugins/link
check $? "  ... and is not in the archive"
rm -f "${DATA:?}/plugins/link"
mv "$DATA/world/level.dat" "$T/level.dat"
n=$(count_in "$DEST" '*')
bk backup
expect "No saved world: nothing is backed up" 1 'No usable saved world'
: >"$DATA/world/level.dat"
bk backup
expect "An empty level.dat: nothing is backed up" 1 'No usable saved world'
[ "$(count_in "$DEST" '*')" = "$n" ]
check $? "  ... and the older backup is still there"
mv "$T/level.dat" "$DATA/world/level.dat"
mkdir "$SETTINGS/.backup-lock"
printf '%s\n' "$$" >"$SETTINGS/.backup-lock/pid"
bk backup
expect "A second backup at the same time is refused" 1 'Another backup is running'
[ -f "$SETTINGS/.backup-lock/pid" ]
check $? "  ... and does not remove the first one's lock"
(exit 0) &
dead=$!
wait "$dead"
printf '%s\n' "$dead" >"$SETTINGS/.backup-lock/pid"
mkdir "$WORK/runtime/.backup-staging.abcdef"
sleep 1
bk backup
expect "The lock and staging folder of a killed backup are cleaned up" 0 '^saved: '
no_leftovers "$DEST"
check $? "  ... completely"

# --- The backup folder ------------------------------------------------------

say ""
say "The backup folder"
refused() { # refused NAME VALUE PATTERN
  set_env MC_BACKUP_DIR "$2"
  bk backup
  expect "$1" 1 "$3"
  no_leftovers "$DEST" || fail "  ... and leaves nothing behind"
}
refused "Not set" "" 'MC_BACKUP_DIR is not set'
refused "A missing folder (and it is not created)" ./runtime/nope 'does not exist'
[ ! -e "$WORK/runtime/nope" ] || fail "  ... it was created"
refused "A drive that is not connected" "/Volumes/mcms-test-no-such-drive/backups" 'not connected'
[ ! -e /Volumes/mcms-test-no-such-drive ] || fail "  ... it was created"
printf 'x\n' >"$T/file"
refused "A file in place of the folder" "$T/file" 'is a file'
mkdir "$DATA/backups"
refused "A folder inside the data folder" ./runtime/data/backups 'inside the data folder'
rmdir "$DATA/backups"
refused "The folder that contains the data folder" ./runtime 'contains the data folder'
mkdir "$WORK/docs"
refused "A folder Git does not ignore" ./docs 'not in a folder under ./runtime/'
mkdir "$T/locked"
chmod 500 "$T/locked"
refused "A folder without write permission" "$T/locked" 'cannot be written to'
(
  # shellcheck source=lib/backup-dest.sh
  . "$ROOT/scripts/lib/backup-dest.sh"
  BDEST_VOLUMES_ROOT="$T/Volumes"
  mkdir -p "$BDEST_VOLUMES_ROOT/Drive/backups"
  bdest_check "$BDEST_VOLUMES_ROOT/Drive/backups" "$DATA" "$WORK" host | grep -q 'not connected'
)
check $? "An empty folder that macOS left in place of a drive is refused"

set_env MC_BACKUP_DIR ./runtime/backups
set_role host
bk backup
expect "A host Mac: the same disk as the world is refused" 1 'same disk as the world'
set_role ""
bk backup
expect "A Mac without a role: the same disk is refused" 1 'same disk as the world'
set_role development
bk backup
expect "A development Mac: the same disk gives a warning" 0 'WARN .*same disk as the world'

image() { # image NAME SIZE: a mounted disk image at $T/mnt-NAME
  mkdir "$T/mnt-$1" && hdiutil create -quiet -size "$2" -fs HFS+ -volname "mcms-$1" "$T/$1.dmg" &&
    hdiutil attach -quiet -nobrowse -mountpoint "$T/mnt-$1" "$T/$1.dmg"
}
if image full 12m && image small 12m; then
  set_role host
  refused_dir="$T/mnt-full"
  set_env MC_BACKUP_DIR "$refused_dir"
  bk backup
  expect "A host Mac: another disk is accepted" 0 'different disk volume'
  (cd "$refused_dir" && rm -f mcms-*.tar.gz mcms-*.sha256)
  dd if=/dev/zero of="$refused_dir/filler" bs=1m 2>/dev/null
  bk backup
  expect "A full disk is refused" 1 'Not enough free space|cannot be written to'
  [ "$(count_in "$refused_dir" 'mcms-*')" = 0 ]
  check $? "  ... and nothing was written"

  # Room according to the last backup, but the world has grown past the disk.
  set_env MC_BACKUP_DIR "$T/mnt-small"
  bk backup
  cp -R "$DATA" "$T/data.saved"
  head -c 20000000 /dev/urandom >"$DATA/world/dimensions/minecraft/overworld/region/r.1.0.mca"
  bk backup
  expect "A disk that fills up while writing is reported" 1 'could not be written'
  [ "$(count_in "$T/mnt-small" 'mcms-*')" = 2 ] && no_leftovers "$T/mnt-small"
  check $? "  ... no unfinished archive is left, and the older backup stays"
  rm -rf "${DATA:?}" && mv "$T/data.saved" "$DATA"

  hdiutil detach -quiet "$T/mnt-small"
  mkdir "$T/mnt-readonly"
  if hdiutil attach -quiet -readonly -nobrowse -mountpoint "$T/mnt-readonly" "$T/small.dmg"; then
    set_env MC_BACKUP_DIR "$T/mnt-readonly"
    bk backup
    expect "A drive mounted read-only is refused" 1 'cannot be written to'
  else
    skip "A drive mounted read-only is refused" "The disk image could not be mounted."
  fi
  set_role development
else
  skip "Full disk, read-only drive, and other disk" "A disk image could not be created."
fi

# --- Retention --------------------------------------------------------------

say ""
say "Retention"
fresh_dest
bk backup scheduled
SEED="$T/seed.tar.gz"
mv "$(newest)" "$SEED"
fresh_dest
HASH=$(shasum -a 256 "$SEED" | cut -c1-64)
plant() { # plant NAME [SOURCE]
  cp "${2:-$SEED}" "$DEST/$1"
  if [ -z "${2:-}" ]; then
    printf '%s  %s\n' "$HASH" "$1" >"$DEST/$1.sha256"
  else
    printf '%s  %s\n' "$(shasum -a 256 "$2" | cut -c1-64)" "$1" >"$DEST/$1.sha256"
  fi
}
# Every 6 hours for 120 days, then one every 5 days back to 400 days.
now=$(date +%s)
i=1
while [ "$i" -le 480 ]; do
  plant "mcms-$(date -r $((now - i * 21600)) +%Y%m%d-%H%M%S)-scheduled.tar.gz"
  i=$((i + 1))
done
i=125
while [ "$i" -le 400 ]; do
  plant "mcms-$(date -r $((now - i * 86400)) +%Y%m%d-%H%M%S)-manual.tar.gz"
  i=$((i + 5))
done
find "$DEST" -name 'mcms-*.tar.gz' -exec basename {} \; | sort >"$T/pool"
# Things that must survive whatever their age.
plant mcms-20240101-000000-pre-upgrade-v0.0.1.tar.gz
plant mcms-20240102-000000-pre-upgrade-v0.0.2.tar.gz
plant mcms-20240103-000000-before-move.tar.gz
plant mcms-20241399-000000-manual.tar.gz
cp "$SEED" "$DEST/mcms-20240104-000000-manual.tar.gz"
rm -rf "${T:?}/evil" && mkdir "$T/evil" && tar -xf "$SEED" -C "$T/evil"
sed -i '' 's/^mac_id=.*/mac_id=0000000000000000/' "$T/evil/manifest.txt"
(cd "$T/evil" && tar -czf "$T/other-mac.tar.gz" manifest.txt data)
plant mcms-20240105-000000-scheduled.tar.gz "$T/other-mac.tar.gz"
cp "$SEED" "$T/outside.tar.gz"
ln -s "$T/outside.tar.gz" "$DEST/mcms-20240106-000000-manual.tar.gz"
printf '%s  x\n' "$HASH" >"$DEST/mcms-20240106-000000-manual.tar.gz.sha256"
mkdir "$DEST/mcms-20240107-000000-manual.tar.gz"
printf 'x\n' >"$DEST/my-notes.txt"
printf 'x\n' >"$DEST/world-copy.tar.gz"
# Read the folder the way an operator would see it: names only.
listing() { (cd "$DEST" && find . -mindepth 1 -maxdepth 1 ! -name '*.sha256' -print | sed 's|^\./||' | sort); }
listing | grep -vxF -f "$T/pool" >"$T/others"

n_before=$(listing | wc -l | tr -d ' ')
bk backup pre-upgrade-v9
expect "A pre-upgrade backup prunes nothing" 0 'Nothing pruned'
[ "$(listing | wc -l | tr -d ' ')" = $((n_before + 1)) ]
check $? "  ... and every older backup is still there"
newest | sed 's|.*/||' >>"$T/others"

bk backup scheduled
expect "A scheduled backup prunes by the rule" 0 'Pruned [1-9][0-9]*; kept the newest 48'
NEW=$(printf '%s\n' "$OUT" | sed -n 's|^saved: .*/\(mcms-[^ ]*\) .*|\1|p')
# What should be left, worked out separately in Perl.
{ cat "$T/pool"; printf '%s\n' "$NEW"; } | sort -r | perl -MPOSIX=strftime -MTime::Local -ne '
  chomp; my ($y, $m, $d) = /^mcms-(\d{4})(\d\d)(\d\d)-/;
  my @t = gmtime(timegm(0, 0, 12, $d, $m - 1, $y));
  my %key = (d => "$y$m$d", w => strftime("%G-%V", @t), m => "$y$m");
  my %max = (d => 14, w => 8, m => 6);
  my $keep = $. <= 48;
  for (keys %key) { if (!$seen{$_}{$key{$_}}++) { $keep = 1 if ++$n{$_} <= $max{$_} } }
  print "$_\n" if $keep;' | sort >"$T/want-pool"
sort "$T/want-pool" "$T/others" >"$T/want"
listing >"$T/got"
if cmp -s "$T/want" "$T/got"; then
  pass "Exactly 48 recent, 14 daily, 8 weekly, and 6 monthly backups are left ($(wc -l <"$T/want-pool" | tr -d ' ') of $(($(wc -l <"$T/pool") + 1)))"
else
  fail "Exactly 48 recent, 14 daily, 8 weekly, and 6 monthly backups are left" "$(diff "$T/want" "$T/got" | head -4 | tr '\n' ' ')"
fi
bad=""
while IFS= read -r f; do [ -e "$DEST/$f" ] || [ -L "$DEST/$f" ] || bad="$bad $f"; done <"$T/others"
[ -z "$bad" ] && [ -f "$T/outside.tar.gz" ]
check $? "Pre-upgrade and named backups, another Mac's, links, folders, and other files stay" "Gone:$bad"
bad=$(cd "$DEST" && for f in *.sha256; do [ -e "${f%.sha256}" ] || [ -L "${f%.sha256}" ] || printf '%s ' "$f"; done)
[ -z "$bad" ]
check $? "Checksum files of pruned backups are gone too" "Left: $bad"

# Two more on one old day: the newer stands in for the older, but is damaged.
fresh_dest
i=0
while [ "$i" -lt 48 ]; do
  plant "mcms-$(date -r $((now - i * 600 - 600)) +%Y%m%d-%H%M%S)-scheduled.tar.gz"
  i=$((i + 1))
done
old=$(date -r $((now - 5 * 86400)) +%Y%m%d)
plant "mcms-$old-080000-scheduled.tar.gz"
plant "mcms-$old-200000-scheduled.tar.gz"
printf 'X' | dd of="$DEST/mcms-$old-200000-scheduled.tar.gz" bs=1 seek=3000 conv=notrunc 2>/dev/null
bk backup scheduled
expect "A damaged backup is reported when pruning relies on it" 1 'does not match its checksum: it may be damaged'
[ -f "$DEST/mcms-$old-080000-scheduled.tar.gz" ] && printf '%s\n' "$OUT" | grep -q '^saved: '
check $? "  ... the good older one is kept, and the new backup is saved"
cp "$SEED" "$DEST/mcms-$old-200000-scheduled.tar.gz"
bk backup scheduled
[ "$RC" -eq 0 ] && [ ! -e "$DEST/mcms-$old-080000-scheduled.tar.gz" ] && [ -e "$DEST/mcms-$old-200000-scheduled.tar.gz" ]
check $? "  ... and is pruned once the newer one is good again"

# --- A running server -------------------------------------------------------

say ""
say "While a server runs (disposable world)"
eula_accepted() {
  local f
  for f in "$REAL_ENV" "$ROOT/.env" "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/../.env"; do
    [ -r "$f" ] || continue
    sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && return 0
  done
  return 1
}
blocker=""
if [ "$BOOT" -eq 0 ]; then
  blocker="--no-boot was given."
elif ! eula_accepted; then
  blocker="The Minecraft EULA is not accepted in your .env (MINECRAFT_EULA)."
elif ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  blocker="The pinned image is not on this Mac."
elif nc -z -G 2 127.0.0.1 25565 >/dev/null 2>&1; then
  blocker="Something uses 127.0.0.1:25565. If it is your server, run 'make stop' first."
fi

srv_rcon() { docker exec "$CID" rcon-cli "$@" 2>&1; }
# "save-on" answers "already turned on" only if saving was on.
saving_is_on() { srv_rcon save-on | grep -q 'already turned on'; }
started_at() { docker inspect --format '{{.State.StartedAt}} {{.State.Running}}' "$CID" 2>/dev/null; }
shim() { # shim NAME: the script on standard input replaces command NAME
  cat >"$SHIMS/$1"
  chmod +x "$SHIMS/$1"
}
bk_shimmed() {
  OUT=$(cd "$WORK" && PATH="$SHIMS:$PATH" ./scripts/backup.sh backup 2>&1)
  RC=$?
}
sign_text() { srv_rcon data get block 0 100 0 front_text.messages; }

if [ -n "$blocker" ]; then
  skip "Backups of a running server" "$blocker"
else
  rm -rf "${DATA:?}"
  fresh_dest
  set_env MINECRAFT_EULA TRUE
  say "      (booting a throwaway server; this takes a few minutes)"
  rm -f "${SETTINGS:?}/world-state"
  OUT=$(cd "$WORK" && printf 'new world\n' | make data-init 2>&1 && make up 2>&1)
  RC=$?
  CID=$(test_container)
  if [ "$RC" -ne 0 ] || [ -z "$CID" ]; then
    fail "The throwaway server starts" "$(printf '%s\n' "$OUT" | grep FAIL | head -2 | tr '\n' ' ')"
  else
    pass "The throwaway server starts"
    sed -n 's/^password=//p' "$DATA/.rcon-cli.env" | tr -d '"' >"$SECRET"
    srv_rcon forceload add 0 0 >/dev/null
    srv_rcon setblock 0 100 0 'minecraft:oak_sign{front_text:{messages:["backup test sign","","",""]}}' >/dev/null
    sign_text | grep -q 'backup test sign'
    check $? "A test sign is placed" "$(sign_text | head -1)"

    was=$(started_at)
    mark=$(docker info --format '{{.SystemTime}}')
    OUT=$(cd "$WORK" && make backup 2>&1)
    RC=$?
    expect "make backup works while the server runs" 0 'world saving was paused for [0-9]+s'
    say "      $(printf '%s\n' "$OUT" | sed -n 's/.*\(world saving was paused for [0-9]*s\).*/\1/p')"
    [ "$(started_at)" = "$was" ]
    check $? "  ... the server kept running, without a restart"
    saving_is_on
    check $? "  ... world saving is on afterwards"
    docker logs --since "$mark" "$CID" 2>&1 | grep -oE 'saving is now disabled|Saved the game|saving is now enabled' | head -3 | tr '\n' ',' |
      grep -qx 'saving is now disabled,Saved the game,saving is now enabled,'
    check $? "  ... and the log shows: saving off, world saved, saving on"
    GOOD=$(newest)
    rm -rf "${X:?}" && mkdir "$X" && tar -xf "$GOOD" -C "$X"
    [ -s "$SECRET" ] && ! grep -rqF -f "$SECRET" "$X"
    check $? "The real RCON password is nowhere in the archive"
    grep -qx 'server_state=running' "$X/manifest.txt"
    check $? "The manifest says the server was running"

    REAL_CP=$(command -v cp)
    n=$(count_in "$DEST" 'mcms-*')
    printf '#!/bin/bash\nexit 1\n' | shim cp
    bk_shimmed
    expect "A copy that fails stops the backup" 1 'could not be copied'
    saving_is_on
    check $? "  ... and world saving is on again"

    printf '#!/bin/bash\ntouch "%s/copying"\nsleep 6\nexec "%s" "$@"\n' "$T" "$REAL_CP" | shim cp
    rm -f "${T:?}/copying"
    (cd "$WORK" && PATH="$SHIMS:$PATH" exec ./scripts/backup.sh backup >"$T/term.out" 2>&1) &
    pid=$!
    i=0
    while [ ! -e "$T/copying" ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
    kill -TERM "$pid"
    wait "$pid" 2>/dev/null
    [ -e "$T/copying" ] && saving_is_on
    check $? "Stopping the backup in the middle of the copy turns saving on again" "$(tail -2 "$T/term.out" | tr '\n' ' ')"
    no_leftovers "$DEST"
    check $? "  ... and leaves nothing behind"

    # Killed outright, the script cannot clean up: the container's timer must.
    sed -i '' 's/^BK_TIMER_S=.*/BK_TIMER_S=15/' "$WORK/scripts/backup.sh"
    rm -f "${T:?}/copying"
    (cd "$WORK" && PATH="$SHIMS:$PATH" exec ./scripts/backup.sh backup >"$T/kill.out" 2>&1) &
    pid=$!
    i=0
    while [ ! -e "$T/copying" ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
    mark=$(docker info --format '{{.SystemTime}}')
    kill -KILL "$pid"
    wait "$pid" 2>/dev/null
    sleep 25
    [ -e "$T/copying" ] && docker logs --since "$mark" "$CID" 2>&1 | grep -q 'saving is now enabled' && saving_is_on
    check $? "If the backup is killed outright, the timer in the container turns saving on again"
    cp "$ROOT/scripts/backup.sh" "$WORK/scripts/backup.sh"

    printf '#!/bin/bash\n[ -e "%s/stopped" ] || { touch "%s/stopped"; docker stop "%s" >/dev/null; }\nexec "%s" "$@"\n' "$T" "$T" "$CID" "$REAL_CP" | shim cp
    bk_shimmed
    expect "A server that stops during the copy: the copy is not kept" 1 'started, stopped, or restarted during the copy'
    [ "$(count_in "$DEST" 'mcms-*')" = "$n" ] && no_leftovers "$DEST"
    check $? "None of these left a backup, and the good one is still there"

    # The archive must bring the world back.
    (cd "$WORK" && make stop >/dev/null 2>&1)
    rm -rf "${DATA:?}" && cp -R "$X/data" "$DATA"
    OUT=$(cd "$WORK" && make up 2>&1)
    RC=$?
    expect "A server starts from the unpacked backup" 0 '^ready: '
    CID=$(test_container)
    sign_text | grep -q 'backup test sign'
    check $? "  ... and the test sign is there"
    sed -n 's/^password=//p' "$DATA/.rcon-cli.env" | tr -d '"' >>"$SECRET"
    (cd "$WORK" && make stop >/dev/null 2>&1)
  fi
  (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
fi

say ""
say "Your server"
[ "$(real_containers)" = "$REAL_BEFORE" ]
check $? "Containers of $REAL_PROJECT are unchanged"
[ -z "$(test_container)" ]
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

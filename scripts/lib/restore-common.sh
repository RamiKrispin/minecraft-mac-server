#!/bin/bash
# Shared by scripts/restore-test.sh and scripts/restore.sh: find a backup,
# verify it, unpack it into a new folder, and compare its versions with the
# pins. Sourced, never run by itself.
#
# Source scripts/server.sh first. This file uses its output helpers (pass, fail,
# warn, info, note, refuse, show_path), SRV_ROOT, SRV_WORLD, and the PIN_*
# values that load_pins sets.
#
# A backup is three things that must agree:
#   mcms-<YYYYMMDD-HHMMSS>-<label>.tar.gz          the archive
#   mcms-<YYYYMMDD-HHMMSS>-<label>.tar.gz.sha256   its checksum (shasum -a 256)
#   manifest.txt inside the archive: key=value lines (format, created, label,
#     repository_version, git_commit, the four pins of config/versions.env,
#     world, role, and from 0.1.1 world_id), a line "files:", then one "shasum -a 256" line per file
#     under data/. Other keys are ignored.
#
# Only verified contents are ever used: nothing here writes outside the new
# folder the caller names. Must run on the stock macOS /bin/bash 3.2.

RST_NAME_RE='^mcms-[0-9]{8}-[0-9]{6}-[A-Za-z0-9._-]+\.tar\.gz$'
RST_FORMAT=1

# Set by the functions below.
RST_ARCHIVE=""     # absolute path of the backup
RST_BYTES=0        # size of its files once unpacked
MF_CREATED=""
MF_LABEL=""
MF_REPO=""
MF_IMAGE=""
MF_MINECRAFT=""
MF_PAPER=""
MF_JAVA=""
MF_WORLD=""
MF_WORLD_ID=""     # "" in a backup from before 0.1.1
MF_ROLE=""

# setting KEY: the value Compose would use: the shell first, then .env.
setting() {
  if printenv "$1" >/dev/null 2>&1; then
    printenv "$1"
  elif [ -f "$SETTINGS_ENV" ]; then
    sed -n "s/^$1=//p" "$SETTINGS_ENV" | tail -1 | tr -d '\r'
  fi
}

# The backup folder from MC_BACKUP_DIR, as an absolute path. Sets RST_DIR.
backup_folder() {
  RST_DIR=$(setting MC_BACKUP_DIR)
  case "$RST_DIR" in
    '')
      refuse "MC_BACKUP_DIR is not set, so there is no backup folder to look in" \
        "Set it in .env, or name the file with its path: BACKUP=/path/to/mcms-....tar.gz"
      return 1
      ;;
    /*) ;;
    *) RST_DIR="$SRV_ROOT/${RST_DIR#./}" ;;
  esac
  if [ ! -d "$RST_DIR" ] || [ ! -r "$RST_DIR" ] || [ ! -x "$RST_DIR" ]; then
    refuse "The backup folder is missing or cannot be read: $(show_path "$RST_DIR")" \
      "Check MC_BACKUP_DIR in .env. If it is on an external drive or a NAS, connect it."
    return 1
  fi
}

# Prints the newest backup in DIR by the time in its name. Skips links, partial
# files, and any other name.
newest_backup() {
  local f n best="" stamp best_stamp=""
  for f in "$1"/mcms-*.tar.gz; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    n=${f##*/}
    [[ "$n" =~ $RST_NAME_RE ]] || continue
    stamp=${n:5:15}
    if [ -z "$best" ] || [[ "$stamp" > "$best_stamp" ]]; then
      best=$f
      best_stamp=$stamp
    fi
  done
  printf '%s' "$best"
}

# find_backup NAME: sets RST_ARCHIVE. NAME is a path, a bare file name in
# MC_BACKUP_DIR, or empty for the newest backup there.
find_backup() {
  local want=$1 dir
  case "$want" in
    '')
      backup_folder || return 1
      RST_ARCHIVE=$(newest_backup "$RST_DIR")
      if [ -z "$RST_ARCHIVE" ]; then
        refuse "No backup found in $(show_path "$RST_DIR")" "Run 'make backup' first."
        return 1
      fi
      ;;
    */*) RST_ARCHIVE=$want ;;
    *)
      backup_folder || return 1
      RST_ARCHIVE="$RST_DIR/$want"
      ;;
  esac
  if [ ! -f "$RST_ARCHIVE" ] || [ ! -r "$RST_ARCHIVE" ]; then
    refuse "The backup does not exist or cannot be read: $(show_path "$RST_ARCHIVE")"
    return 1
  fi
  if ! [[ "${RST_ARCHIVE##*/}" =~ $RST_NAME_RE ]]; then
    refuse "Not a finished backup: ${RST_ARCHIVE##*/}" \
      "A backup is named mcms-<date>-<time>-<label>.tar.gz. A '.partial' file was never completed."
    return 1
  fi
  dir=$(CDPATH='' cd "$(dirname "$RST_ARCHIVE")" >/dev/null 2>&1 && pwd -P) || return 1
  RST_ARCHIVE="$dir/${RST_ARCHIVE##*/}"
  pass "Backup: $(show_path "$RST_ARCHIVE")"
}

# Checks the checksum, then the list of what the archive holds, before anything
# is unpacked: only manifest.txt and data/, plain files and folders only.
# Sets RST_BYTES.
check_archive() {
  local sum_file="$RST_ARCHIVE.sha256" want got names listing bad
  if [ ! -r "$sum_file" ]; then
    refuse "The checksum file is missing: ${sum_file##*/}" \
      "It is written next to every backup. When you copy a backup to another Mac, copy both files."
    return 1
  fi
  want=$(sed -n '1s/^\([0-9a-f]\{64\}\)[[:space:]].*/\1/p' "$sum_file")
  got=$(shasum -a 256 <"$RST_ARCHIVE" 2>/dev/null | cut -d' ' -f1)
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    refuse "The checksum does not match: the backup is damaged or incomplete" "Use another backup."
    return 1
  fi
  pass "Checksum matches"

  if ! names=$(tar -tzf "$RST_ARCHIVE" 2>/dev/null) ||
    ! listing=$(tar --numeric-owner -tvzf "$RST_ARCHIVE" 2>/dev/null); then
    refuse "The archive cannot be read" "Use another backup."
    return 1
  fi
  bad=$(printf '%s\n' "$names" | grep -Ev '^(manifest\.txt|data/.*|data)$' | head -3)
  [ -n "$bad" ] || bad=$(printf '%s\n' "$names" | grep -E '(^|/)\.\.(/|$)' | head -3)
  if [ -n "$bad" ]; then
    refuse "The archive holds paths a backup never has, so it was not unpacked" "$bad"
    return 1
  fi
  if printf '%s\n' "$listing" | grep -Evq '^[-d]'; then
    refuse "The archive holds links or special files, so it was not unpacked" \
      "A backup holds only plain files and folders."
    return 1
  fi
  if ! printf '%s\n' "$names" | grep -qx 'manifest\.txt' ||
    ! printf '%s\n' "$names" | grep -qx "data/$SRV_WORLD/level\.dat"; then
    refuse "The archive has no manifest.txt or no saved world (data/$SRV_WORLD/level.dat)" "Use another backup."
    return 1
  fi
  RST_BYTES=$(printf '%s\n' "$listing" | awk '{ s += $5 } END { printf "%.0f", s }')
  pass "Holds only a manifest and the data folder ($(printf '%s\n' "$listing" | grep -c '^-') files, $((RST_BYTES / 1048576)) MB unpacked)"
}

# check_space DIR EXTRA_MB: room for the unpacked backup plus EXTRA_MB.
check_space() {
  local free_kb need_kb
  free_kb=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }')
  need_kb=$((RST_BYTES / 1024 + $2 * 1024))
  case "$free_kb" in
    '' | *[!0-9]*)
      refuse "The free space could not be read for $(show_path "$1")"
      return 1
      ;;
  esac
  if [ "$free_kb" -lt "$need_kb" ]; then
    refuse "Not enough free space: $((need_kb / 1024)) MB needed, $((free_kb / 1024)) MB free" \
      "Free some space on the disk that holds $(show_path "$1")."
    return 1
  fi
  pass "Enough free space ($((need_kb / 1024)) MB needed)"
}

# unpack_backup DIR: unpacks into DIR, a new empty folder the caller created,
# then checks every file against the manifest. Sets the MF_* values.
unpack_backup() {
  local dir=$1 m="$1/manifest.txt" format sums unlisted
  if ! tar -xzf "$RST_ARCHIVE" -C "$dir" --no-same-owner 2>/dev/null; then
    refuse "The backup could not be unpacked"
    return 1
  fi
  mf() { sed '/^files:$/,$d' "$m" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
  format=$(mf format)
  if [ "$format" != "$RST_FORMAT" ]; then
    refuse "Unknown backup format '${format:-none}' (this release reads format $RST_FORMAT)" \
      "Use the repository version that made the backup."
    return 1
  fi
  MF_CREATED=$(mf created)
  MF_LABEL=$(mf label)
  MF_REPO=$(mf repository_version)
  MF_IMAGE=$(mf MINECRAFT_IMAGE)
  MF_MINECRAFT=$(mf MINECRAFT_VERSION)
  MF_PAPER=$(mf PAPER_BUILD)
  MF_JAVA=$(mf JAVA_MAJOR)
  MF_WORLD=$(mf world)
  MF_WORLD_ID=$(mf world_id)
  MF_ROLE=$(mf role)
  unset -f mf
  if [ -z "$MF_IMAGE" ] || [ -z "$MF_MINECRAFT" ] || [ -z "$MF_PAPER" ] || [ -z "$MF_JAVA" ]; then
    refuse "The manifest does not name all four versions" "Use another backup."
    return 1
  fi
  if [ "$MF_WORLD" != "$SRV_WORLD" ]; then
    refuse "The backup holds a world named '$MF_WORLD', not '$SRV_WORLD'"
    return 1
  fi
  sums=$(sed '1,/^files:$/d' "$m")
  if [ -z "$sums" ] || printf '%s\n' "$sums" | grep -Evq '^[0-9a-f]{64}  data/.'; then
    refuse "The file list in the manifest is missing or malformed" "Use another backup."
    return 1
  fi
  if ! (cd "$dir" && printf '%s\n' "$sums" | shasum -a 256 -c --status 2>/dev/null); then
    refuse "Some files do not match the manifest" "Use another backup."
    return 1
  fi
  unlisted=$( (
    cd "$dir" && find data -type f | sort >"$dir/.found" &&
      printf '%s\n' "$sums" | cut -c67- | sort | comm -13 - "$dir/.found" | head -3
  ))
  rm -f "$dir/.found"
  if [ -n "$unlisted" ]; then
    refuse "The archive holds files the manifest does not list" "$unlisted"
    return 1
  fi
  if [ ! -s "$dir/data/$SRV_WORLD/level.dat" ]; then
    refuse "The saved world in the backup is damaged: level.dat is empty" "Use another backup."
    return 1
  fi
  pass "Unpacked; all $(printf '%s\n' "$sums" | wc -l | tr -d ' ') files match the manifest"
  info "Made ${MF_CREATED:-at an unknown time}, label ${MF_LABEL:-none}, by version ${MF_REPO:-unknown} on a ${MF_ROLE:-unknown} Mac"
}

# Files a backup must leave out (see the plan). Prints names only, one per line.
left_in_files() {
  (
    cd "$1/data" || exit 0
    find . \( -name '.rcon-cli.env' -o -name '.rcon-cli.yaml' -o -name '.env' -o -name eula.txt \
      -o -name key.pem -o -ipath '*/floodgate/*key.*' \) -type f | sed 's|^\./||'
    grep -Eo '^(rcon\.password|management-server-secret|management-server-tls-keystore-password)=.' \
      server.properties 2>/dev/null | sed 's/^\(.*\)=.*/server.properties (\1)/'
  )
}

# version_newer A B: succeeds when version A is newer than B (26.10 > 26.3).
version_newer() {
  [ "$1" != "$2" ] && printf '%s\n%s\n' "$1" "$2" | awk -F. '
    NR == 1 { n = split($0, a, ".") }
    NR == 2 { m = split($0, b, "."); if (m > n) n = m
      for (i = 1; i <= n; i++) if (a[i] + 0 != b[i] + 0) exit !(a[i] + 0 > b[i] + 0)
      exit 1 }'
}

# The versions of the backup against config/versions.env. A world opened by a
# newer Minecraft cannot go back, so a difference is refused unless the operator
# sets ALLOW_VERSION_CHANGE=1, and a backup from a newer Minecraft always is.
check_pins_match() {
  if [ "$MF_IMAGE" = "$PIN_IMAGE" ] && [ "$MF_MINECRAFT" = "$PIN_MINECRAFT" ] &&
    [ "$MF_PAPER" = "$PIN_PAPER" ] && [ "$MF_JAVA" = "$PIN_JAVA" ]; then
    pass "Versions match $SRV_VERSIONS_REL (Minecraft $PIN_MINECRAFT, Paper build $PIN_PAPER, Java $PIN_JAVA)"
    return 0
  fi
  local was="Backup: Minecraft $MF_MINECRAFT, Paper build $MF_PAPER, Java $MF_JAVA. Here: Minecraft $PIN_MINECRAFT, Paper build $PIN_PAPER, Java $PIN_JAVA."
  if version_newer "$MF_MINECRAFT" "$PIN_MINECRAFT"; then
    refuse "The backup is from a newer Minecraft than this repository version runs" "$was" \
      "An older server cannot open it. Use repository version ${MF_REPO:-that made it} or newer."
    return 1
  fi
  if [ "${ALLOW_VERSION_CHANGE:-}" != 1 ]; then
    refuse "The backup was made with other versions than $SRV_VERSIONS_REL" "$was" \
      "To go back to the old versions, check out repository version ${MF_REPO:-that made it} first." \
      "To open this backup with the versions here instead, add ALLOW_VERSION_CHANGE=1. A world cannot go back to an older Minecraft afterwards; the backup file itself does not change."
    return 1
  fi
  warn "The backup was made with other versions (allowed by ALLOW_VERSION_CHANGE=1)"
  note "$was"
}

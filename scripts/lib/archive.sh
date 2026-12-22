# shellcheck shell=bash
# The backup archive: its name, contents, manifest, checks, and retention rule.
# Source it; it runs nothing by itself and prints nothing unless a comment says
# so. A function that fails sets AR_ERROR to a plain sentence.
#
# Archive:   mcms-<YYYYMMDD-HHMMSS>-<label>.tar.gz   (local time)
# Checksum:  <archive>.sha256, one "shasum -a 256" line with the bare file name
# Members:   manifest.txt first, then data/... Regular files and folders only.
# manifest.txt holds key=value lines, then the line "files:", then one
# "shasum -a 256" line for every file under data/.
#
# To check an archive by hand, in an empty folder:
#   tar -xf <archive> && sed '1,/^files:$/d' manifest.txt | shasum -a 256 -c
#
# Must run on the stock macOS /bin/bash 3.2.

AR_FORMAT=1
AR_WORLD=world                  # must match LEVEL in compose.minecraft.yaml
# What a backup holds, relative to the data folder. Everything else is left
# out: the server files that the pinned image downloads again, eula.txt (the
# operator accepts the EULA on each Mac), the RCON password files, older logs.
AR_INCLUDE="$AR_WORLD server.properties whitelist.json ops.json banned-players.json banned-ips.json usercache.json bukkit.yml spigot.yml commands.yml config plugins logs/latest.log"
# server.properties settings that hold a secret. Their value is blank in the
# archive; the live file is never changed.
AR_SECRET_PROPERTIES="rcon.password management-server-secret management-server-tls-keystore-password"

AR_LABEL_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,49}$'
AR_NAME_RE='^mcms-([0-9]{4}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])-([01][0-9]|2[0-3])[0-5][0-9][0-5][0-9])-([A-Za-z0-9][A-Za-z0-9._-]{0,49})\.tar\.gz$'

# Retention (ADR-010).
AR_KEEP_RECENT=48
AR_KEEP_DAILY=14
AR_KEEP_WEEKLY=8
AR_KEEP_MONTHLY=6
# Only backups with these labels are ever pruned. Any other label was typed by
# the operator for a reason (pre-upgrade-..., before-move), so it stays.
AR_PRUNED_LABELS="scheduled manual"

AR_ERROR=""
AR_STAMP=""
AR_LABEL=""
AR_FILES=0

# bsdtar needs a UTF-8 locale to store file names that are not plain ASCII.
# COPYFILE_DISABLE keeps macOS "._" files out.
ar_tar() { LC_ALL=en_US.UTF-8 COPYFILE_DISABLE=1 /usr/bin/tar "$@"; }

# ar_parse_name NAME: sets AR_STAMP and AR_LABEL. Returns 1 for any other name.
ar_parse_name() {
  [[ "$1" =~ $AR_NAME_RE ]] || return 1
  AR_STAMP=${BASH_REMATCH[1]}
  AR_LABEL=${BASH_REMATCH[5]}
}

ar_label_is_pruned() {
  local l
  for l in $AR_PRUNED_LABELS; do
    [ "$1" = "$l" ] && return 0
  done
  return 1
}

# ar_list DIR: prints the names of the archives in DIR, newest first. Symbolic
# links, folders, and other names are ignored.
ar_list() {
  local f
  for f in "$1"/mcms-*.tar.gz; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    ar_parse_name "${f##*/}" && printf '%s\n' "${f##*/}"
  done | sort -r
}

# ar_manifest FILE: prints the archive's manifest.txt (reads only its start).
ar_manifest() { ar_tar -xOqf "$1" manifest.txt 2>/dev/null; }

# ar_manifest_get KEY: reads a manifest on standard input, prints one value.
ar_manifest_get() {
  awk -v k="$1=" '/^files:$/ { exit } index($0, k) == 1 { print substr($0, length(k) + 1); exit }'
}

# An identifier for this Mac that does not reveal its name or serial number.
# Retention uses it so a Mac prunes only the backups it made itself.
ar_mac_id() {
  local uuid
  uuid=$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p')
  [ -n "$uuid" ] || return 1
  printf 'mcms:%s' "$uuid" | shasum -a 256 | cut -c1-16
}

# --- Writing ----------------------------------------------------------------

# ar_size_kb DATA: prints the size in KiB of what a backup of DATA would hold.
ar_size_kb() {
  local item total=0 kb
  for item in $AR_INCLUDE; do
    [ -e "$1/$item" ] || continue
    kb=$(du -sk "$1/$item" 2>/dev/null | cut -f1)
    total=$((total + ${kb:-0}))
  done
  printf '%s\n' "$total"
}

# ar_copy DATA STAGE: copies the included items to STAGE/data. On the same APFS
# volume cp -c makes clones, so even a large world takes moments.
ar_copy() {
  local data=$1 stage=$2 item
  rm -rf "${stage:?}/data"
  mkdir -p "$stage/data/logs" && chmod 755 "$stage/data" "$stage/data/logs" || {
    AR_ERROR="The staging folder could not be created"
    return 1
  }
  for item in $AR_INCLUDE; do
    [ -e "$data/$item" ] || [ -L "$data/$item" ] || continue
    if ! cp -cRp "$data/$item" "$stage/data/$item" 2>/dev/null; then
      rm -rf "${stage:?}/data/$item"
      # Not APFS, or a file changed under the copy: one plain try.
      if ! cp -Rp "$data/$item" "$stage/data/$item" 2>/dev/null; then
        AR_ERROR="$item could not be copied from the data folder"
        return 1
      fi
    fi
  done
  rmdir "$stage/data/logs" 2>/dev/null
  return 0
}

# ar_find_secrets DIR: prints files that must never be in a backup.
ar_find_secrets() {
  find "$1" \( -iname '.rcon-cli*' -o -iname '.env' -o -iname '.env.*' -o -iname 'key.pem' \
    -o \( -ipath '*/floodgate/*' -iname 'key.*' \) \) -print
  [ ! -e "$1/eula.txt" ] || printf '%s\n' "$1/eula.txt"
}

# ar_clean STAGE: removes secrets, links, and special files from the copy.
# Sets AR_LINKS to the number of links and special files left out.
AR_LINKS=0
ar_clean() {
  local stage=$1 f key
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rm -rf "${f:?}" || { AR_ERROR="A secret file could not be removed from the copy"; return 1; }
  done <<EOT
$(ar_find_secrets "$stage/data")
EOT
  if [ -n "$(ar_find_secrets "$stage/data")" ]; then
    AR_ERROR="A secret file could not be removed from the copy"
    return 1
  fi
  AR_LINKS=$(find "$stage/data" ! -type f ! -type d -print | wc -l | tr -d ' ')
  if [ "$AR_LINKS" -gt 0 ]; then
    find "$stage/data" ! -type f ! -type d -exec rm -f {} + || { AR_ERROR="A link could not be removed from the copy"; return 1; }
  fi
  if [ -n "$(find "$stage/data" -name '*[[:cntrl:]\\]*' -print | head -1)" ]; then
    AR_ERROR="A file name in the data folder contains a backslash or a control character"
    return 1
  fi
  f="$stage/data/server.properties"
  if [ -f "$f" ]; then
    for key in $AR_SECRET_PROPERTIES; do
      # A setting may be written "key=value", "key: value", or "key value".
      AR_KEY=$key perl -i -pe 's/^\s*\Q$ENV{AR_KEY}\E(?:\s*[=:].*|\s+.*|\s*)$/$ENV{AR_KEY}=/' "$f" ||
        { AR_ERROR="The secrets in the copy of server.properties could not be blanked"; return 1; }
    done
    ar_properties_blank "$f" || return 1
  fi
}

# ar_properties_blank FILE: are all secret settings in FILE blank?
ar_properties_blank() {
  local key
  for key in $AR_SECRET_PROPERTIES; do
    if AR_KEY=$key perl -ne 'BEGIN { $bad = 1 } if (/^\s*\Q$ENV{AR_KEY}\E(?:\s*[=:]\s*|\s+)\S/) { $bad = 0; last } END { exit $bad }' "$1"; then
      AR_ERROR="server.properties in the backup has a value for $key"
      return 1
    fi
  done
}

# ar_write_manifest STAGE: reads the key=value lines on standard input and
# writes STAGE/manifest.txt with the checksum of every file.
ar_write_manifest() {
  local stage=$1 n m
  {
    printf 'format=%s\n' "$AR_FORMAT"
    cat
    printf 'files:\n'
    (cd "$stage" && find data -type f -print0 | sort -z | xargs -0 shasum -a 256)
  } >"$stage/manifest.txt" || { AR_ERROR="The manifest could not be written"; return 1; }
  n=$(find "$stage/data" -type f -print | wc -l | tr -d ' ')
  m=$(sed '1,/^files:$/d' "$stage/manifest.txt" | grep -Ec '^[0-9a-f]{64}  data/')
  if [ "$n" != "$m" ] || [ "$n" = 0 ]; then
    AR_ERROR="The manifest lists $m files, but the copy has $n"
    return 1
  fi
}

# ar_pack STAGE FILE: writes the archive. The owner is a fixed name, so the
# archive does not hold the operator's account name.
ar_pack() {
  if ! ar_tar --no-xattrs --no-acls --no-fflags --no-mac-metadata \
    --uid 1000 --gid 1000 --uname minecraft --gname minecraft \
    -czf "$2" -C "$1" manifest.txt data 2>/dev/null; then
    AR_ERROR="The archive could not be written. The backup folder may be full or disconnected"
    return 1
  fi
}

# --- Checking ---------------------------------------------------------------

ar_nfc() { perl -MUnicode::Normalize -CS -ne 'print NFC($_)'; }

ar_sha() { shasum -a 256 "$1" 2>/dev/null | cut -c1-64; }

# ar_check_sum FILE: 0 the checksum matches, 1 it does not, 2 no checksum file.
ar_check_sum() {
  local want name
  [ -f "$1.sha256" ] && [ ! -L "$1.sha256" ] || return 2
  read -r want name <"$1.sha256" || [ -n "$want" ] || return 1
  [ "${name#\*}" = "${1##*/}" ] || return 1
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ "$(ar_sha "$1")" = "$want" ]
}

# ar_verify_contents FILE TMP: reads the whole archive, unpacks it into the
# empty folder TMP, and compares every file with the manifest. Sets AR_FILES.
ar_verify_contents() {
  local file=$1 tmp=$2 bad manifest
  AR_FILES=0
  if ! ar_tar -tf "$file" >"$tmp.list" 2>/dev/null || ! ar_tar -tvf "$file" >"$tmp.long" 2>/dev/null; then
    AR_ERROR="The archive cannot be read to its end"
    rm -f "${tmp:?}.list" "${tmp:?}.long"
    return 1
  fi
  bad=$(grep -Ev '^(manifest\.txt|data/?|data/.+)$' "$tmp.list" | head -1)
  [ -n "$bad" ] || bad=$(grep -E '(^|/)\.\.(/|$)' "$tmp.list" | head -1)
  [ -n "$bad" ] || bad=$(sort "$tmp.list" | uniq -d | head -1)
  [ -n "$bad" ] || bad=$(grep -Ev '^[-d]' "$tmp.long" | head -1)
  manifest=$(head -1 "$tmp.list")
  rm -f "${tmp:?}.list" "${tmp:?}.long"
  if [ -n "$bad" ]; then
    AR_ERROR="The archive holds something a backup never does (an unexpected path, a link, or a duplicate)"
    return 1
  fi
  if [ "$manifest" != manifest.txt ]; then
    AR_ERROR="The archive does not start with manifest.txt"
    return 1
  fi
  if ! ar_tar -xf "$file" -C "$tmp" 2>/dev/null; then
    AR_ERROR="The archive could not be unpacked for the check (is the Mac's disk full?)"
    return 1
  fi
  if [ "$(ar_manifest_get format <"$tmp/manifest.txt")" != "$AR_FORMAT" ]; then
    AR_ERROR="The manifest is missing or has an unknown format"
    return 1
  fi
  sed '1,/^files:$/d' "$tmp/manifest.txt" >"$tmp/.sums"
  # macOS tar may store or unpack a name in another Unicode form (é as one
  # character or as e plus an accent), so both lists are compared in one form.
  if [ "$(sed 's/^[0-9a-f]*  //' "$tmp/.sums" | ar_nfc | sort)" != "$(cd "$tmp" && find data -type f -print | ar_nfc | sort)" ] ||
    [ -n "$(sed 's/^[0-9a-f]*  //' "$tmp/.sums" | ar_nfc | sort | uniq -d)" ]; then
    AR_ERROR="The files in the archive are not the ones the manifest lists"
    return 1
  fi
  if ! (cd "$tmp" && shasum -a 256 -c .sums >/dev/null 2>&1); then
    AR_ERROR="A file in the archive does not match its checksum in the manifest"
    return 1
  fi
  if [ ! -s "$tmp/data/$AR_WORLD/level.dat" ]; then
    AR_ERROR="The archive has no saved world (data/$AR_WORLD/level.dat)"
    return 1
  fi
  if [ -n "$(ar_find_secrets "$tmp/data")" ]; then
    AR_ERROR="The archive holds a secret file that must never be in a backup"
    return 1
  fi
  if [ -f "$tmp/data/server.properties" ]; then
    ar_properties_blank "$tmp/data/server.properties" || return 1
  fi
  AR_FILES=$(wc -l <"$tmp/.sums" | tr -d ' ')
}

# --- Retention --------------------------------------------------------------

# ar_retention: reads archive names on standard input, newest first, and prints
#   NAME<TAB>TIERS<TAB>INSTEAD
# for each. TIERS lists why it is kept (recent, daily, weekly, monthly), or is
# "-" when no tier needs it. INSTEAD then lists the kept backups that stand in
# for it in the tiers it is still young enough for, or is "-". Days, weeks
# (from Monday), and months without a backup do not use up a place.
ar_retention() {
  awk -v recent="$AR_KEEP_RECENT" -v daily="$AR_KEEP_DAILY" -v weekly="$AR_KEEP_WEEKLY" -v monthly="$AR_KEEP_MONTHLY" '
    function day_number(y, m, d,   era, yoe, doy) {
      if (m <= 2) y--
      era = int(y / 400); yoe = y - era * 400
      doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
      return era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468
    }
    function tier(kind, key, max, label) {
      key = kind SUBSEP key
      if (!(key in first)) {
        first[key] = $0
        if (++count[kind] <= max) { open[key] = 1; tiers = tiers (tiers == "" ? "" : ",") label }
      } else if (key in open) {
        if (index(" " instead " ", " " first[key] " ") == 0) instead = instead (instead == "" ? "" : " ") first[key]
      }
    }
    {
      day = substr($0, 6, 8)
      tiers = (NR <= recent) ? "recent" : ""
      instead = ""
      tier("d", day, daily, "daily")
      tier("w", int((day_number(substr(day, 1, 4) + 0, substr(day, 5, 2) + 0, substr(day, 7, 2) + 0) + 3) / 7), weekly, "weekly")
      tier("m", substr(day, 1, 6), monthly, "monthly")
      printf "%s\t%s\t%s\n", $0, (tiers == "" ? "-" : tiers), (tiers != "" || instead == "" ? "-" : instead)
    }'
}

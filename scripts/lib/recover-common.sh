# shellcheck shell=bash
# Shared by scripts/recover.sh, scripts/world.sh, and scripts/healthcheck.sh: what
# make world-recover leaves in the record, and what the backups say about which
# world this Mac has. Source it after scripts/server.sh. Nothing here writes.
# Must run on the stock macOS /bin/bash 3.2.

# rc_recovered: after ws_load, did make world-recover open play on this Mac, and
# was there no move since? Prints when and how, for the screen. Returns 1 if not.
rc_recovered() {
  local how
  [ "$WS_STATUS" = ok ] && [ "$WS_STATE" = active ] || return 1
  [[ "$WS_STEP" =~ ^recovered-([0-9]{4})([0-9]{2})([0-9]{2})-(restored|repaired)$ ]] || return 1
  case "${BASH_REMATCH[4]}" in
    restored) how="a backup was restored" ;;
    *) how="the record was repaired" ;;
  esac
  printf "Play was opened by 'make world-recover' on %s-%s-%s: %s" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "$how"
}

# rc_own_backups DIR [MAC...]: the backups in DIR that one of these Macs made
# (without MAC: any Mac) and that name their world, newest first:
# "world ID<TAB>file name". Reads only the manifests, so a damaged backup may be
# among them.
rc_own_backups() {
  local dir=$1 name manifest id mac made
  shift
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  for name in $(ar_list "$dir"); do
    manifest=$(ar_manifest "$dir/$name") || continue
    id=$(printf '%s\n' "$manifest" | ar_manifest_get world_id)
    made=$(printf '%s\n' "$manifest" | ar_manifest_get mac_id)
    ws_valid_world_id "$id" || continue
    [ $# -gt 0 ] || printf '%s\t%s\n' "$id" "$name"
    for mac in "$@"; do
      if [ "$made" = "$mac" ]; then
        printf '%s\t%s\n' "$id" "$name"
        break
      fi
    done
  done
}

# rc_holds DATA ARCHIVE: does DATA hold exactly the files of the backup? Every
# file is read.
rc_holds() {
  local sums want have
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  sums=$(ar_manifest "$2" | sed '1,/^files:$/d')
  want=$(printf '%s\n' "$sums" | grep -Ec '^[0-9a-f]{64}  data/.')
  have=$(find "$1" -type f ! -name .DS_Store -print | wc -l | tr -d ' ')
  [ "$want" -gt 0 ] && [ "$want" = "$have" ] || return 1
  (cd "$1" && printf '%s\n' "$sums" | sed 's|^\([0-9a-f]*  \)data/|\1|' | shasum -a 256 -c --status 2>/dev/null)
}

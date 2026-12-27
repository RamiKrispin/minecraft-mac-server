# shellcheck shell=bash
# May this Mac run its world? The record that answers it, the two files that prove
# a move between Macs, and the marker that a move leaves in the place of the data
# folder (ADR-014). Source it; it runs nothing by itself.
#
# THE RULE: only a record that reads completely, belongs to this Mac and to this
# settings folder, and says "active" allows play. Everything else blocks it: no
# record, an empty, cut-off, changed, unreadable, or unknown one, and one written
# on another Mac or for another settings folder. A new caller asks ws_allows_play,
# and never tests for the states that forbid play.
#
# ---------------------------------------------------------------------------
# FILE FORMATS (fixed; the move commands are written against this text)
#
# All four files share these rules:
#   - Plain text: "key=value" lines, each ending in one newline. Exactly the keys
#     below, in this order, each once. No blank line, comment, or carriage return.
#   - The first line names the format. The last line is "sum=" and the SHA-256 of
#     every byte before it. It catches damage and hand edits. It is not a
#     signature: it does not prove who wrote the file.
#   - At most 8192 bytes. A plain file, never a link.
#   - Written complete under another name in the same folder, then renamed.
#   - A file that breaks any rule counts as damaged. Any change to the keys gets a
#     new number in the format line, and older code refuses it as unknown.
#
# Values used more than once:
#   world_id  32 lower-case hex digits, random. One per world, for good: it moves
#             with the world and is in every backup manifest as "world_id=".
#   attempt   16 lower-case hex digits: 12 random ones and 4 check digits, made
#             by ws_new_attempt. One per move. This is the "destination code"
#             that make move-prepare prints and make move-out takes as TO=.
#   *_mac     ar_mac_id: a hash that does not reveal the Mac's name or serial.
#   folder_id ws_folder_id: a hash of the full path of the settings folder.
#   time      UTC, as 2026-12-26T18:00:00Z. For people only; nothing compares it.
#
# 1. The record: <settings folder>/world-state, mode 600
#      format=mcms-world-state-1
#      state=      one of the states below
#      world_id=   or "none" where the table says so
#      attempt=    or "none"
#      mac_id=     the Mac that wrote it
#      folder_id=  the settings folder it was written for. A copy of that folder on
#                  the same Mac would otherwise be a second record for one world,
#                  and stay "active" after the world has moved away
#      step=       the last step that was started, 1 to 40 of a-z 0-9 "-", or
#                  "none". For make move-status only; nothing is allowed by it.
#                  In state active, "recovered-<YYYYMMDD>-restored" or
#                  "-repaired" says that make world-recover opened play
#      updated=    time
#      sum=
#
#      State             Play  world_id  attempt  Meaning
#      active            yes   yes       none     this Mac runs the world
#      creating          no    yes       none     make data-init has not finished
#      setup-incomplete  no    none      yes      new Mac: make move-prepare ran, and
#                                                 not every gate has passed
#      placing           no    yes       yes      new Mac: gate 5 is recorded, the
#                                                 world is being put in place. The
#                                                 move counts as completed: it can
#                                                 only go on to active, never to
#                                                 aborted, and gives no release file
#      retired           no    yes       yes      old Mac: the backup is proven, the
#                                                 world is being shut away
#      handed-off        no    yes       yes      old Mac: recorded just before the
#                                                 handoff file is written
#      aborted           no    none/yes  yes      new Mac: this attempt is refused
#                                                 for good
#
#      The last failed step of a move is "step" in a state other than active.
#
# 2. The handoff file: <backup file name>.handoff, next to the backup
#      Written by the old Mac as its very last step, after the state handed-off.
#      format=mcms-handoff-1
#      attempt=            the destination code of the new Mac
#      world_id=
#      from_mac=           the old Mac
#      created=            time
#      backup=             the archive's file name, without a folder
#      backup_sha256=      of the archive
#      MINECRAFT_IMAGE=    the four pins the backup was made and proven with
#      MINECRAFT_VERSION=
#      PAPER_BUILD=
#      JAVA_MAJOR=
#      allowlist_sha256=   ws_accounts_sum of whitelist.json
#      operators_sha256=   ws_accounts_sum of ops.json
#      sign=               position of the test sign: "X Y Z", or "X Y Z dimension"
#      sign_text=          its expected words, 1 to 200 bytes, no control character
#      sum=
#      It holds no player name and no account ID.
#
# 3. The release file: mcms-<attempt>.release
#      Written by the new Mac after the state aborted, never after placing.
#      format=mcms-release-1
#      attempt=            the attempt that is given up
#      world_id=           or "none", if no handoff file had arrived yet
#      from_mac=           the new Mac
#      created=            time
#      sum=
#      The old Mac accepts it only in the state retired or handed-off, for the
#      same attempt, and for the same world_id unless that is "none".
#
# 4. The marker: <data folder>, a plain file in the place of the folder
#      Written by the old Mac after it renamed its data folder, and before the
#      record says handed-off.
#      format=mcms-moved-1
#      note=               a fixed sentence, for a person who opens the file
#      attempt=
#      world_id=
#      created=            time
#      sum=
#      It is for what does not read the record. Releases before 0.1.1 create a
#      missing data folder in "make restore" and "make data-init", and would open
#      the old copy again; with a file in its place they refuse, and Docker cannot
#      mount it. This release allows nothing because of it. It is removed only when
#      this Mac gets a world again: make move-cancel, make move-in, and make
#      world-recover, each just before the folder goes there.
#
# Where they are: make move-out puts the archive, its .sha256 file, and the
# handoff file in <settings folder>/move (WS_MOVE_DIR). make move-in copies them
# to MC_BACKUP_DIR. The world waits in <data folder>.incoming-<attempt> on the
# new Mac, and in <data folder>.moved-<time>-<attempt> on the old one. Any of
# these, and the marker, counts as a trace of a move (ws_move_traces).
# ---------------------------------------------------------------------------
#
# Uses SETTINGS_DIR (settings.sh) and ar_mac_id (archive.sh): source those first.
# It prints only from ws_refuse, ws_describe, ws_next, ws_typed, and ws_lock. Those
# need the output helpers (refuse, note, show_path) of scripts/server.sh.
# Must run on the stock macOS /bin/bash 3.2.

WS_FILE="$SETTINGS_DIR/world-state"
WS_MOVE_DIR="$SETTINGS_DIR/move"
WS_LOCK="$SETTINGS_DIR/.world-lock"
WS_MAX_BYTES=8192

WS_RECORD_FORMAT=mcms-world-state-1
WS_HANDOFF_FORMAT=mcms-handoff-1
WS_RELEASE_FORMAT=mcms-release-1
WS_MARKER_FORMAT=mcms-moved-1               # scripts/preflight.sh knows it too
WS_RECORD_KEYS="format state world_id attempt mac_id folder_id step updated sum"
WS_HANDOFF_KEYS="format attempt world_id from_mac created backup backup_sha256 MINECRAFT_IMAGE MINECRAFT_VERSION PAPER_BUILD JAVA_MAJOR allowlist_sha256 operators_sha256 sign sign_text sum"
WS_RELEASE_KEYS="format attempt world_id from_mac created sum"
WS_MARKER_KEYS="format note attempt world_id created sum"
WS_MARKER_NOTE="This is not a world. The world that was here moved to another Mac. Leave this file here: it keeps older releases from opening an old copy."

WS_CLAIM_PHRASE="no other Mac runs this world"
WS_NEW_PHRASE="new world"
WS_OWN_PHRASE="this is my world"

# Set by ws_load.
#   WS_STATUS  ok, missing, unreadable, damaged, unknown, foreign, copied, or
#              no-mac-id.
#              The other values are filled in only when it is ok.
WS_STATUS=""
WS_WHY=""                       # what is wrong, one plain sentence part
WS_STATE=""
WS_WORLD=""
WS_ATTEMPT=""
WS_STEP=""
WS_UPDATED=""
WS_SEAL=""                      # the sum line: tells one version from the next
WS_DOC=""                       # the text ws_doc_read read
WS_ERROR=""                     # why a write or a read failed

# --- Values -------------------------------------------------------------------

ws_hex() { LC_ALL=C od -An -v -tx1 -N "$1" /dev/urandom | tr -d ' \n'; }
ws_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

ws_valid_world_id() { [[ "$1" =~ ^[0-9a-f]{32}$ ]]; }
ws_valid_mac() { [[ "$1" =~ ^[0-9a-f]{16}$ ]]; }
ws_valid_time() { [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; }
ws_valid_sha() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }
# The full path as the system has it, whatever link or letter case leads there.
ws_folder_id() {
  local path
  path=$(CDPATH='' cd "$SETTINGS_DIR" 2>/dev/null && /bin/pwd -P) && [ -n "$path" ] || return 1
  printf 'mcms-folder:%s' "$path" | shasum -a 256 | cut -c1-16
}
ws_valid_step() { [[ "$1" =~ ^[a-z0-9-]{1,40}$ ]]; }

ws_new_world_id() {
  local id
  id=$(ws_hex 16)
  ws_valid_world_id "$id" || return 1
  printf '%s' "$id"
}

# The check digits catch a mistyped code before the old Mac retires its world for
# an attempt that no Mac has.
ws_attempt_check() { printf 'mcms-attempt:%s' "$1" | shasum -a 256 | cut -c1-4; }
ws_new_attempt() {
  local id
  id=$(ws_hex 6)
  [[ "$id" =~ ^[0-9a-f]{12}$ ]] || return 1
  printf '%s%s' "$id" "$(ws_attempt_check "$id")"
}
ws_valid_attempt() {
  [[ "$1" =~ ^[0-9a-f]{16}$ ]] && [ "$(ws_attempt_check "${1:0:12}")" = "${1:12:4}" ]
}

# ws_accounts_sum FILE WORLD_ID: one checksum for the account IDs in a
# whitelist.json or ops.json, whatever their order or letter case. For ops.json
# it covers the operator level too. The world ID goes in first, so equal lists of
# two worlds do not look equal. A missing file is an empty list. Returns 1 when
# the file is there but is not such a list.
ws_accounts_sum() {
  local ids=""
  if [ -e "$1" ] || [ -L "$1" ]; then
    ids=$(/usr/bin/perl -MJSON::PP -e '
      local $/; open(my $h, "<", $ARGV[0]) or exit 1;
      my $l = eval { decode_json(<$h>) }; ref $l eq "ARRAY" or exit 1;
      my %seen;
      for (@$l) {
        ref $_ eq "HASH" or exit 1;
        my $u = lc($_->{uuid} // "");
        $u =~ /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/ or exit 1;
        my $v = $_->{level} // "";
        $v =~ /^[0-9]*$/ or exit 1;
        $seen{"$u $v"} = 1;
      }
      print "$_\n" for sort keys %seen;' "$1" 2>/dev/null) || return 1
  fi
  printf 'mcms-accounts:%s\n%s\n' "$2" "$ids" | shasum -a 256 | cut -c1-64
}

# --- Reading and writing a file of these formats --------------------------------

# ws_doc_read FILE KEYS: reads FILE into WS_DOC when it follows every rule in the
# header, with exactly KEYS in that order. Returns 0 good, 1 cannot be read,
# 2 damaged, 3 another format than the first of KEYS expects (the caller compares
# the format itself; 3 means that the keys do not fit but the sum does).
ws_doc_read() {
  local file=$1 keys=$2 text body last sum have
  WS_DOC=""
  WS_ERROR=""
  if [ -L "$file" ] || [ ! -f "$file" ]; then
    WS_ERROR="it is not a plain file"
    return 1
  fi
  # Opened once, so that a file replaced in the meantime is read as the old one or
  # the new one, never as a mix. The "x" keeps the newlines at the end, which $( )
  # would drop. A shell variable cannot hold a NUL byte, so that is refused here.
  text=$(/usr/bin/perl -e '
    my ($f, $max) = @ARGV;
    open(my $h, "<", $f) or exit 1; binmode $h;
    my ($t, $n) = ("", 0);
    while ($n = sysread($h, $t, 4096, length $t)) { exit 4 if length $t > $max }
    exit 1 unless defined $n;
    exit 3 if $t eq "";
    exit 5 if $t =~ /\0/;
    print $t, "x" or exit 1;' "$file" "$WS_MAX_BYTES" 2>/dev/null)
  case $? in
    0) ;;
    3) WS_ERROR="it is empty"; return 2 ;;
    4) WS_ERROR="it is too large"; return 2 ;;
    5) WS_ERROR="it holds bytes that do not belong there"; return 2 ;;
    *) WS_ERROR="it cannot be read"; return 1 ;;
  esac
  text=${text%x}
  case "$text" in
    *$'\n') ;;
    *)
      WS_ERROR="it is cut off"
      return 2
      ;;
  esac
  last=${text%$'\n'}
  last=${last##*$'\n'}
  body=${text%"$last"$'\n'}
  sum=$(printf '%s' "$body" | shasum -a 256 | cut -c1-64)
  if ! ws_valid_sha "$sum" || [ "$last" != "sum=$sum" ]; then
    WS_ERROR="it is cut off or was changed"
    return 2
  fi
  have=$(printf '%s' "$text" | sed 's/=.*//' | tr '\n' ' ')
  WS_DOC=$text
  if [ "$have" != "$keys " ]; then
    WS_ERROR="its contents are not known to this release"
    return 3
  fi
  return 0
}

# ws_doc_get KEY: one value of WS_DOC.
ws_doc_get() { printf '%s' "$WS_DOC" | sed -n "s/^$1=//p" | head -1; }

# ws_to_disk PATH: returns when the file or folder is on the disk itself. macOS
# keeps written data in the memory of the drive too, and fsync does not wait for
# that. Before a file proves something to the other Mac, what it is based on must
# survive a power cut.
ws_to_disk() {
  /usr/bin/perl -MIO::Handle -e '
    open(my $h, "<", $ARGV[0]) or exit 1;
    defined fcntl($h, 51, 0) or $h->sync or exit 1;  # 51: F_FULLFSYNC' "$1" 2>/dev/null || sync
}

# ws_doc_write FILE [new]: the lines on standard input, with the sum line added,
# as FILE. With "new" it never replaces a file that is already there, also not
# one that appears at the last moment. FILE is complete or untouched. Call it
# without a pipe, or WS_ERROR is lost.
ws_doc_write() {
  local file=$1 mode=${2:-replace} dir=${1%/*} tmp body sum old_umask rc=1
  WS_ERROR="${file##*/} could not be written"
  body=$(cat && printf x) || return 1
  body=${body%x}
  sum=$(printf '%s' "$body" | shasum -a 256 | cut -c1-64)
  ws_valid_sha "$sum" || return 1
  # mv would put the new file INTO a folder of that name.
  if { [ -e "$file" ] || [ -L "$file" ]; } && { [ -L "$file" ] || [ ! -f "$file" ]; }; then
    WS_ERROR="${file##*/} is not a plain file"
    return 1
  fi
  old_umask=$(umask)
  umask 077
  tmp=$(mktemp "$dir/.${file##*/}.XXXXXX" 2>/dev/null)
  umask "$old_umask"
  [ -n "$tmp" ] || return 1
  if printf '%ssum=%s\n' "$body" "$sum" >"$tmp" 2>/dev/null &&
    printf '%ssum=%s\n' "$body" "$sum" | cmp -s - "$tmp"; then
    # On the disk before it gets its name, so a power cut leaves the old file or
    # the new one.
    ws_to_disk "$tmp"
    if [ "$mode" = new ]; then
      # A hard link fails when the name exists. Some drives (ExFAT, many NAS
      # folders) have no hard links: there mv -n, which leaves $tmp when it does
      # nothing.
      if ln "$tmp" "$file" 2>/dev/null; then
        rc=0
      elif [ ! -e "$file" ] && [ ! -L "$file" ] && mv -n "$tmp" "$file" 2>/dev/null && [ ! -e "$tmp" ]; then
        rc=0
      else
        WS_ERROR="${file##*/} already exists or could not be written"
      fi
    elif mv -f "$tmp" "$file" 2>/dev/null; then
      rc=0
    fi
    [ "$rc" -ne 0 ] || ws_to_disk "$dir"
  fi
  rm -f "${tmp:?}"
  [ "$rc" -eq 0 ] || return 1
  WS_ERROR=""
}

# --- The record -----------------------------------------------------------------

# ws_fits STATE WORLD ATTEMPT: do they belong together (the table above)?
ws_fits() {
  local world=yes attempt=yes
  [ "$2" = none ] && world=none || ws_valid_world_id "$2" || return 1
  [ "$3" = none ] && attempt=none || ws_valid_attempt "$3" || return 1
  case "$1:$world:$attempt" in
    active:yes:none | creating:yes:none) ;;
    setup-incomplete:none:yes) ;;
    placing:yes:yes | retired:yes:yes | handed-off:yes:yes) ;;
    aborted:none:yes | aborted:yes:yes) ;;
    *) return 1 ;;
  esac
}
ws_known_state() {
  case "$1" in
    active | creating | setup-incomplete | placing | retired | handed-off | aborted) return 0 ;;
  esac
  return 1
}

# ws_load: reads the record. Sets WS_STATUS and the values. Never prints, never
# writes. Always returns 0: ask ws_allows_play, or look at WS_STATUS.
ws_load() {
  local rc mac state world attempt
  WS_STATUS=unreadable WS_WHY="" WS_STATE="" WS_WORLD="" WS_ATTEMPT="" WS_STEP="" WS_UPDATED="" WS_SEAL=""
  if [ ! -e "$WS_FILE" ] && [ ! -L "$WS_FILE" ]; then
    # In a folder that cannot be searched, every file looks missing.
    if [ -e "$SETTINGS_DIR" ] && { [ ! -d "$SETTINGS_DIR" ] || [ ! -r "$SETTINGS_DIR" ] || [ ! -x "$SETTINGS_DIR" ]; }; then
      WS_WHY="the settings folder cannot be read"
      return 0
    fi
    WS_STATUS=missing
    WS_WHY="there is no record"
    return 0
  fi
  ws_doc_read "$WS_FILE" "$WS_RECORD_KEYS"
  rc=$?
  WS_WHY=$WS_ERROR
  case "$rc" in
    0) ;;
    1) return 0 ;;
    3) WS_STATUS=unknown; return 0 ;;
    *) WS_STATUS=damaged; return 0 ;;
  esac
  state=$(ws_doc_get state)
  if [ "$(ws_doc_get format)" != "$WS_RECORD_FORMAT" ] || ! ws_known_state "$state"; then
    WS_STATUS=unknown
    WS_WHY="its contents are not known to this release"
    return 0
  fi
  world=$(ws_doc_get world_id)
  attempt=$(ws_doc_get attempt)
  if ! ws_fits "$state" "$world" "$attempt" || ! ws_valid_mac "$(ws_doc_get mac_id)" ||
    ! ws_valid_mac "$(ws_doc_get folder_id)" || ! ws_valid_step "$(ws_doc_get step)" || ! ws_valid_time "$(ws_doc_get updated)"; then
    WS_STATUS=damaged
    WS_WHY="its values do not fit together"
    return 0
  fi
  mac=$(ar_mac_id)
  if ! ws_valid_mac "$mac"; then
    WS_STATUS=no-mac-id
    WS_WHY="this Mac could not be identified"
    return 0
  fi
  if [ "$(ws_doc_get mac_id)" != "$mac" ]; then
    WS_STATUS=foreign
    WS_WHY="it was written on another Mac"
    return 0
  fi
  if [ "$(ws_doc_get folder_id)" != "$(ws_folder_id)" ]; then
    WS_STATUS=copied
    WS_WHY="it was written for another settings folder"
    return 0
  fi
  WS_STATE=$state
  WS_WORLD=$world
  WS_ATTEMPT=$attempt
  WS_STEP=$(ws_doc_get step)
  WS_UPDATED=$(ws_doc_get updated)
  WS_SEAL=$(ws_doc_get sum)
  WS_STATUS=ok
}

# After ws_load: may this Mac run the world? The only question that opens play.
ws_allows_play() { [ "$WS_STATUS" = ok ] && [ "$WS_STATE" = active ]; }

ws_render() { # ws_render STATE WORLD ATTEMPT STEP MAC FOLDER
  printf 'format=%s\nstate=%s\nworld_id=%s\nattempt=%s\nmac_id=%s\nfolder_id=%s\nstep=%s\nupdated=%s\n' \
    "$WS_RECORD_FORMAT" "$1" "$2" "$3" "$5" "$6" "$4" "$(ws_now)"
}

ws_write() { # ws_write MODE STATE WORLD ATTEMPT STEP
  local mac folder
  mac=$(ar_mac_id)
  if ! ws_valid_mac "$mac"; then
    WS_ERROR="this Mac could not be identified"
    return 1
  fi
  folder=$(ws_folder_id)
  if ! ws_valid_mac "$folder"; then
    WS_ERROR="the settings folder cannot be read"
    return 1
  fi
  if ! ws_known_state "$2" || ! ws_fits "$2" "$3" "$4" || ! ws_valid_step "$5"; then
    WS_ERROR="a record with these values is not allowed"
    return 1
  fi
  ws_doc_write "$WS_FILE" "$1" < <(ws_render "$2" "$3" "$4" "$5" "$mac" "$folder") || return 1
  # Read back: what counts is what the next command will see.
  ws_load
  if [ "$WS_STATUS" != ok ] || [ "$WS_STATE:$WS_WORLD:$WS_ATTEMPT:$WS_STEP" != "$2:$3:$4:$5" ]; then
    WS_ERROR="the record does not read back as it was written"
    return 1
  fi
}

# ws_create STATE WORLD ATTEMPT [STEP]: the first record. Fails when there is
# anything at its path, also a damaged one. On failure WS_ERROR says why.
ws_create() { ws_write new "$1" "$2" "$3" "${4:-none}"; }

# ws_update STATE WORLD ATTEMPT [STEP]: replaces the record that ws_load read last.
# Fails when it was not readable, or changed since. Between the check and the write
# there is a moment, so a caller that can meet another command holds ws_lock.
ws_update() {
  local seal=$WS_SEAL was=$WS_STATUS
  ws_load
  if [ "$was" != ok ] || [ -z "$seal" ] || [ "$WS_STATUS" != ok ] || [ "$WS_SEAL" != "$seal" ]; then
    WS_ERROR="the record changed in the meantime"
    return 1
  fi
  ws_write replace "$1" "$2" "$3" "${4:-none}"
}

# --- One command at a time ----------------------------------------------------------

# ws_lock: held by every command that moves a world, puts a data folder in place,
# or starts the server, for one settings folder. Waits a few seconds, then refuses.
# ws_unlock lets go; safe without the lock.
#
# macOS keeps this lock (flock) and ends it with the process, also after kill -9 or
# a power cut: nothing is ever left to take over. The number in the file is for
# people. Programs that this process starts share the lock, so one that may outlive
# it is started with 9>&-.
WS_LOCKED=0
ws_lock() {
  local pid rc
  [ "$WS_LOCKED" -eq 0 ] || return 0
  if ! { exec 9>>"$WS_LOCK"; } 2>/dev/null; then
    refuse "The settings folder cannot be written: $(settings_show)"
    return 1
  fi
  /usr/bin/perl -MErrno=EWOULDBLOCK -MFcntl=:flock -e '
    open(my $h, ">>&=", 9) or exit 2;
    for (1 .. 50) { flock($h, LOCK_EX | LOCK_NB) and exit 0; exit 2 if $! != EWOULDBLOCK; select(undef, undef, undef, 0.1) }
    exit 1' 2>/dev/null
  rc=$?
  if [ "$rc" -gt 1 ]; then
    exec 9>&-
    refuse "The settings folder is on a drive that cannot lock files: $(settings_show)" "Keep it on this Mac's own disk (MC_CONFIG_DIR)."
    return 1
  fi
  if [ "$rc" -eq 1 ]; then
    exec 9>&-
    pid=$(head -c 20 "$WS_LOCK" 2>/dev/null | tr -cd 0-9)
    refuse "Another command is working with the world of this Mac${pid:+ (process $pid)}" \
      "It moves, restores, or starts it. Wait for it to finish, then try again."
    return 1
  fi
  WS_LOCKED=1
  printf '%s\n' "$$" >"$WS_LOCK"
}
ws_unlock() {
  [ "$WS_LOCKED" -eq 1 ] || return 0
  WS_LOCKED=0
  : >"$WS_LOCK"
  # For the programs that still share it, too.
  /usr/bin/perl -MFcntl=:flock -e 'open(my $h, ">>&=", 9); flock($h, LOCK_UN)' 2>/dev/null
  exec 9>&-
}

# --- Handoff and release files ----------------------------------------------------

# ws_valid_sign and ws_valid_sign_text: as in make restore-test.
ws_valid_sign() { [[ "$1" =~ ^-?[0-9]{1,8}\ -?[0-9]{1,8}\ -?[0-9]{1,8}(\ [a-z0-9_:]{1,60})?$ ]]; }
ws_valid_sign_text() {
  local n
  n=$(printf '%s' "$1" | wc -c)
  [ "$((n))" -ge 1 ] && [ "$((n))" -le 200 ] && ! printf '%s' "$1" | LC_ALL=C grep -q '[[:cntrl:]]'
}
ws_valid_pin() { [[ "$1" =~ ^[A-Za-z0-9._:/@+-]{1,255}$ ]]; }
ws_valid_backup_name() {
  # shellcheck disable=SC2153 # AR_NAME_RE is set in archive.sh
  [[ "$1" =~ $AR_NAME_RE ]]
}

# ws_check_handoff, ws_check_release: do the values in WS_DOC follow the format?
ws_check_handoff() {
  local k
  [ "$(ws_doc_get format)" = "$WS_HANDOFF_FORMAT" ] &&
    ws_valid_attempt "$(ws_doc_get attempt)" && ws_valid_world_id "$(ws_doc_get world_id)" &&
    ws_valid_mac "$(ws_doc_get from_mac)" && ws_valid_time "$(ws_doc_get created)" &&
    ws_valid_backup_name "$(ws_doc_get backup)" || return 1
  for k in backup_sha256 allowlist_sha256 operators_sha256; do
    ws_valid_sha "$(ws_doc_get "$k")" || return 1
  done
  for k in MINECRAFT_IMAGE MINECRAFT_VERSION PAPER_BUILD JAVA_MAJOR; do
    ws_valid_pin "$(ws_doc_get "$k")" || return 1
  done
  ws_valid_sign "$(ws_doc_get sign)" && ws_valid_sign_text "$(ws_doc_get sign_text)"
}
ws_check_release() {
  local world
  world=$(ws_doc_get world_id)
  [ "$(ws_doc_get format)" = "$WS_RELEASE_FORMAT" ] &&
    ws_valid_attempt "$(ws_doc_get attempt)" && { [ "$world" = none ] || ws_valid_world_id "$world"; } &&
    ws_valid_mac "$(ws_doc_get from_mac)" && ws_valid_time "$(ws_doc_get created)"
}

# ws_read_handoff FILE, ws_read_release FILE: returns 0 only for a complete file
# of this format, and leaves it in WS_DOC for ws_doc_get. WS_ERROR says why not.
# Whether it is the right file (attempt, world, backup) is for the caller to check.
ws_read_handoff() { ws_read_proof "$1" "$WS_HANDOFF_KEYS" ws_check_handoff; }
ws_read_release() { ws_read_proof "$1" "$WS_RELEASE_KEYS" ws_check_release; }
ws_read_proof() {
  ws_doc_read "$1" "$2" || { WS_DOC=""; return 1; }
  if ! "$3"; then
    WS_DOC=""
    WS_ERROR="its values are not known to this release"
    return 1
  fi
}

# ws_write_handoff FILE, ws_write_release FILE: the lines on standard input,
# without the format and sum lines, as a new file. An existing file is never
# replaced. The result is read back with the strict reader; one that does not
# pass is removed.
ws_write_handoff() { ws_write_proof "$1" "$WS_HANDOFF_FORMAT" ws_read_handoff; }
ws_write_release() { ws_write_proof "$1" "$WS_RELEASE_FORMAT" ws_read_release; }
ws_write_proof() {
  local lines
  lines=$(cat)
  ws_doc_write "$1" new < <(printf 'format=%s\n%s\n' "$2" "$lines") || return 1
  "$3" "$1" && return 0
  rm -f "${1:?}"
  return 1
}

# --- The marker in the place of the data folder --------------------------------------

ws_check_marker() {
  [ "$(ws_doc_get format)" = "$WS_MARKER_FORMAT" ] && [ -n "$(ws_doc_get note)" ] &&
    ws_valid_attempt "$(ws_doc_get attempt)" && ws_valid_world_id "$(ws_doc_get world_id)" &&
    ws_valid_time "$(ws_doc_get created)"
}
ws_read_marker() { ws_read_proof "$1" "$WS_MARKER_KEYS" ws_check_marker; }
# ws_write_marker PATH ATTEMPT WORLD: never replaces anything.
ws_write_marker() {
  ws_write_proof "$1" "$WS_MARKER_FORMAT" ws_read_marker <<EOT
note=$WS_MARKER_NOTE
attempt=$2
world_id=$3
created=$(ws_now)
EOT
}
# ws_is_marker PATH [ATTEMPT]: exactly such a file, complete, and of that move?
# Keeps WS_DOC and WS_ERROR as they are.
ws_is_marker() (
  ws_read_marker "$1" && { [ -z "${2:-}" ] || [ "$(ws_doc_get attempt)" = "$2" ]; }
)
# ws_remove_marker PATH: removes such a file, and nothing else.
ws_remove_marker() { ws_is_marker "$1" && rm -f "${1:?}" && [ ! -e "$1" ]; }

# --- Traces of a move ---------------------------------------------------------------

# ws_move_traces DATA BACKUPS: prints what a move left around this data folder,
# this settings folder, and this backup folder ("" for none), one path per line.
# A folder that cannot be listed counts as a trace: it may hide one.
ws_move_traces() {
  local f
  ! ws_is_marker "$1" || printf '%s\n' "$1"
  for f in "$1".moved-* "$1".incoming-*; do
    { [ -e "$f" ] || [ -L "$f" ]; } && printf '%s\n' "$f"
  done
  if [ -d "$WS_MOVE_DIR" ] && [ -r "$WS_MOVE_DIR" ]; then
    for f in "$WS_MOVE_DIR"/* "$WS_MOVE_DIR"/.[!.]*; do
      [ "${f##*/}" != .DS_Store ] || continue
      if [ -e "$f" ] || [ -L "$f" ]; then
        printf '%s\n' "$WS_MOVE_DIR"
        break
      fi
    done
  elif [ -e "$WS_MOVE_DIR" ] || [ -L "$WS_MOVE_DIR" ]; then
    printf '%s\n' "$WS_MOVE_DIR"
  fi
  if [ -n "$2" ] && [ -d "$2" ]; then
    [ -r "$2" ] || printf '%s\n' "$2"
    for f in "$2"/mcms-*.handoff "$2"/mcms-*.release; do
      { [ -e "$f" ] || [ -L "$f" ]; } && printf '%s\n' "$f"
    done
  fi
  return 0
}

# ws_shut_away DATA: is this folder one that a move shut away or keeps waiting?
# Also through a link. Such a folder is never opened for play.
ws_shut_away() {
  local real
  real=$(CDPATH='' cd "$1" 2>/dev/null && pwd -P)
  case "${1##*/}|${real##*/}" in
    *.moved-* | *.incoming-*) return 0 ;;
  esac
  return 1
}

# --- For the screen --------------------------------------------------------------------

# ws_describe: one line for the record that ws_load read.
ws_describe() {
  case "$WS_STATUS" in
    ok) ;;
    missing) printf 'no record: play is blocked'; return 0 ;;
    *) printf 'the record cannot be used (%s): play is blocked' "$WS_WHY"; return 0 ;;
  esac
  case "$WS_STATE" in
    active) printf 'active: this Mac runs the world' ;;
    creating) printf 'creating: the first world is not finished, play is blocked' ;;
    setup-incomplete) printf 'setup incomplete: a move to this Mac is open, play is blocked' ;;
    placing) printf 'placing: a move to this Mac is almost complete, play is blocked' ;;
    retired) printf 'retired: a move from this Mac is open, play is blocked' ;;
    handed-off) printf 'handed off: the world moved to another Mac, play is blocked' ;;
    aborted) printf 'aborted: a move to this Mac was given up, play is blocked' ;;
  esac
}

# ws_next: the command that goes on from here.
ws_next() {
  case "$WS_STATUS" in
    ok) ;;
    missing)
      printf "If this Mac already runs a world from before 0.1.1, run 'make world-claim' once. For a first world, run 'make data-init'. To move a world here, run 'make move-prepare'."
      return 0
      ;;
    foreign)
      printf "These settings were copied from another Mac. Give this Mac its own settings folder: move this one away, then run 'make settings'."
      return 0
      ;;
    copied)
      printf "This settings folder is a copy, or was moved or renamed. If you moved it, move it back. A copy cannot run the same world: see 'A copied settings folder' in docs/09-troubleshooting.md."
      return 0
      ;;
    no-mac-id) printf 'Restart the Mac, then try again.'; return 0 ;;
    unknown) printf 'It may come from a newer release. Use that release, and do not edit the file.'; return 0 ;;
    *)
      printf "Do not edit or delete it. See 'make up says this Mac may not run the world' in docs/09-troubleshooting.md."
      return 0
      ;;
  esac
  case "$WS_STATE" in
    active) printf "Run 'make up' to start the server." ;;
    creating) printf "Run 'make data-init' again to finish it." ;;
    setup-incomplete | placing) printf "Run 'make move-in' again, as before, to finish the move." ;;
    retired) printf "Run 'make move-out' again, as before, to finish the move, or 'make move-cancel' to give it up." ;;
    handed-off) printf "Finish on the new Mac with 'make move-in'. This Mac must not run the world again." ;;
    aborted) printf "To move a world here, start again with 'make move-prepare'." ;;
  esac
}

# ws_refuse: the FAIL line and its notes for a record that does not allow play.
ws_refuse() {
  case "$WS_STATUS:$WS_STATE" in
    missing:*) refuse "This Mac has no record that it may run a world" "$(ws_next)" ;;
    ok:*) refuse "This Mac may not run the world now ($(ws_describe))" "$(ws_next)" ;;
    *) refuse "The world record cannot be used: $WS_WHY" "Record: $(show_path "$WS_FILE")" "$(ws_next)" ;;
  esac
  return 1
}

# ws_typed PHRASE: asks the operator to type PHRASE. Anything else, or no one to
# ask, is a no. There is no switch that answers for the operator.
ws_typed() {
  local answer=""
  printf '\n  Type "%s" and press Return to go on: ' "$1"
  IFS= read -r answer || [ -n "$answer" ] || answer=""
  [ -t 0 ] || printf '\n'
  [ "$answer" = "$1" ] && return 0
  refuse "Not confirmed, so nothing was changed"
}

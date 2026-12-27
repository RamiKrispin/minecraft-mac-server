# shellcheck shell=bash
# For the test suites only: the real scripts of the releases before 0.1.1, from
# the tags of this clone, against a data folder whose world has moved to another
# Mac. They do not know the world record, so only what the move leaves in the
# place of the folder can stop them. Source it.

OLD_RELEASES="v0.0.1 v0.0.2 v0.0.3 v0.1.0"

# old_releases_here REPOSITORY: does this clone have all the tags?
old_releases_here() {
  local tag
  for tag in $OLD_RELEASES; do
    git -C "$1" rev-parse -q --verify "$tag^{commit}" >/dev/null || return 1
  done
}

# old_checkout REPOSITORY TAG FOLDER PROJECT PORT: that release, with a Compose
# project and a port of its own, and the settings of MC_CONFIG_DIR.
old_checkout() {
  mkdir -p "$3" && git -C "$1" archive "$2" | tar -x -C "$3" || return 1
  sed -i '' "s/^name: .*/name: $4/" "$3/compose.yaml"
  sed -i '' "s/published: \"25565\"/published: \"$5\"/" "$3/compose.minecraft.yaml"
  # Before 0.1.0 the settings were in the checkout.
  cp "$MC_CONFIG_DIR/.env" "$3/.env" && chmod 600 "$3/.env"
}

# old_opens FOLDER PROJECT DATA BACKUP: tries everything in that checkout that
# starts a server or fills a data folder, and Docker Compose by hand. Prints what
# went wrong for the world, or nothing. DATA must stay the same file, with nothing
# new next to it, and no container may run.
old_opens() {
  local dir=$1 project=$2 data=$3 backup=$4 before out rc cmd
  old_look() { ls -la "${data%/*}" | grep -v '^total'; [ ! -f "$data" ] || shasum "$data"; }
  before=$(old_look | grep -v ' \.$\| \.\.$')
  for cmd in up data-init "restore BACKUP=$backup" "up"; do
    # shellcheck disable=SC2086
    out=$(make --no-print-directory -C "$dir" $cmd </dev/null 2>&1)
    rc=$?
    [ "$rc" -ne 0 ] || printf 'make %s went through; ' "${cmd%% *}"
    if printf '%s\n' "$out" | grep -q 'Saved world present'; then printf 'make %s found a world; ' "${cmd%% *}"; fi
  done
  (cd "$dir" && docker compose --env-file "$dir/.env" up -d >/dev/null 2>&1) && printf 'docker compose up went through; '
  [ -z "$(docker ps -q --filter "label=com.docker.compose.project=$project")" ] || printf 'a server runs; '
  (cd "$dir" && docker compose --env-file "$dir/.env" down >/dev/null 2>&1)
  [ "$before" = "$(old_look | grep -v ' \.$\| \.\.$')" ] || printf 'something changed in the place of the data folder; '
  unset -f old_look
}

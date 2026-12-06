#!/bin/bash
# Release checks for v0.0.1, before or after the wave B merge.
#
# Combines the current commit with the wave B branches (those not yet merged)
# into a temporary folder and runs the checks there, with a throwaway .env and
# profile. Only committed files are tested.
#
# It does not read your .env or profile, merge or change any branch, start the
# server, pull an image, or change a Mac setting. The combination leaves one
# unreferenced object in Git, which Git cleans up by itself.
#
# Results are printed and saved under tmp/test-results/ (ignored by Git).
# Result: PASS (exit 0), FAIL (exit 1), or INCOMPLETE when a check was skipped
# (exit 1): a release check that did not run has not passed.

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
BRANCHES="milestone/v0.0.1/compose milestone/v0.0.1/preflight-validate"
RESULT_REL="tmp/test-results/v0.0.1-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"

# Settings in your shell would override the throwaway .env.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file was written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mc-v001.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
WORK="$TMP/checkout"

PASSED=0
FAILED=0
SKIPPED=0
STEP=0
OUT=""
RC=0

step() { STEP=$((STEP + 1)); printf '\n=== Step %d: %s\n' "$STEP" "$1"; }
pass() { PASSED=$((PASSED + 1)); printf '  PASS  %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$1"; }
skip() { SKIPPED=$((SKIPPED + 1)); printf '  SKIP  %s\n' "$1"; }

# run COMMAND...: runs it, prints its output indented, sets OUT and RC.
run() {
  printf '  $ %s\n' "$LABEL"
  OUT=$("$@" 2>&1)
  RC=$?
  [ -z "$OUT" ] || printf '%s\n' "$OUT" | sed 's/^/    | /'
}

in_work() { make --no-print-directory -C "$WORK" "$@"; }

has() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }

# Networks are compared by name: Docker gives its built-in "bridge" network a
# new ID whenever the engine restarts.
docker_objects() {
  {
    docker ps -a --format 'container {{.ID}}'
    docker volume ls --format 'volume {{.Name}}'
    docker network ls --format 'network {{.Name}}'
  } 2>/dev/null | sort
}

combine() {
  local base branch tree
  base=$(git -C "$ROOT" rev-parse HEAD) || return 1
  printf '  base: %s (%s)\n' "$(git -C "$ROOT" rev-parse --short HEAD)" \
    "$(git -C "$ROOT" branch --show-current)"
  for branch in $BRANCHES; do
    if ! git -C "$ROOT" rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
      printf '  %s: branch not found, assuming it is already merged\n' "$branch"
      continue
    fi
    printf '  %s: %s\n' "$branch" "$(git -C "$ROOT" rev-parse --short "refs/heads/$branch")"
    git -C "$ROOT" merge-base --is-ancestor "refs/heads/$branch" "$base" && continue
    tree=$(git -C "$ROOT" merge-tree --write-tree "$base" "refs/heads/$branch") || {
      printf '  conflict while combining %s\n' "$branch"
      return 1
    }
    base=$(GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost \
      GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost \
      git -C "$ROOT" commit-tree "$tree" -p "$base" -p "refs/heads/$branch" -m "throwaway test combination") || return 1
  done
  mkdir -p "$WORK" &&
    git -C "$ROOT" archive -o "$TMP/combined.tar" "$base" &&
    tar -xf "$TMP/combined.tar" -C "$WORK" &&
    git -C "$WORK" init -q &&
    git -C "$WORK" add -A
}

# A .env from the example with a random password, which is never printed.
make_env() {
  (
    umask 077
    openssl rand -base64 24 >"$TMP/password" || exit 1
    awk 'FNR == NR { pw = $0; next }
         $0 == "RCON_PASSWORD=" { print "RCON_PASSWORD=" pw; next }
         { print }' "$TMP/password" "$WORK/.env.example" >"$WORK/.env" &&
      cp "$WORK/.env" "$TMP/env.good"
  ) && [ -s "$TMP/password" ]
}

restore_env() { cp "$TMP/env.good" "$WORK/.env"; }

change_env() { # change_env KEY NEW-LINE (empty NEW-LINE removes the setting)
  awk -v k="$1=" -v line="$2" 'index($0, k) == 1 { if (line != "") print line; next } { print }' \
    "$TMP/env.good" >"$WORK/.env"
}

main() {
  printf 'v0.0.1 release checks, %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"

  step "Tools and Docker engine"
  local tool missing=""
  for tool in git make docker openssl jq; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  if [ -n "$missing" ]; then fail "missing tools:$missing"; else pass "git, make, docker, openssl, jq found"; fi
  LABEL="docker info (server version and platform)"
  run docker info --format '{{.ServerVersion}} {{.OSType}}/{{.Architecture}}'
  if [ "$RC" -eq 0 ]; then pass "Docker engine responds"; else fail "Docker engine is not responding: open Docker Desktop"; fi
  docker_objects >"$TMP/objects.before"

  step "Combine the branches in a temporary folder"
  if combine; then
    pass "combined without conflicts"
  else
    fail "could not combine the branches; the remaining steps cannot run"
    summary
    return
  fi

  step "Your local files are ignored by Git"
  local path source bad=0
  for path in .env .env.bak .env.local .env~ config/site-profile.md tmp/test-results/example.txt runtime/data/example; do
    source=$(git -C "$ROOT" check-ignore -v "$path" 2>/dev/null)
    case "$source" in
      .gitignore:*) printf '  ignored: %s\n' "$path" ;;
      *) printf '  NOT ignored by .gitignore: %s\n' "$path"; bad=1 ;;
    esac
  done
  if [ "$bad" -eq 0 ]; then pass "all ignored by .gitignore"; else fail "some local files are not ignored"; fi
  if git -C "$ROOT" check-ignore -q --no-index .env.example; then
    fail ".env.example is ignored, so changes to it would be lost"
  else
    pass ".env.example is not ignored"
  fi
  if [ -z "$(git -C "$ROOT" ls-files -- .env config/site-profile.md tmp runtime)" ]; then
    pass "none of them is tracked"
  else
    fail "a local file is tracked by Git"
  fi

  step "Automated preflight tests (make test)"
  LABEL="make test"; run in_work test
  if [ "$RC" -eq 0 ]; then pass "make test"; else fail "make test (exit $RC)"; fi

  step "Pinned versions (make versions)"
  LABEL="make versions"; run in_work versions
  if [ "$RC" -eq 0 ] && has "PAPER_BUILD="; then pass "pins printed"; else fail "make versions (exit $RC)"; fi

  if ! make_env; then
    fail "could not create the throwaway .env"
    summary
    return
  fi

  step "AT-01: Compose configuration is valid (make config)"
  LABEL="make config"; run in_work config
  if [ "$RC" -eq 0 ]; then pass "make config"; else fail "make config (exit $RC)"; fi

  step "Resolved image, ports, and EULA"
  local image resolved
  image=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$WORK/config/versions.env")
  # Only the image, ports, and EULA are extracted; the full configuration,
  # which contains the password, is never printed or saved.
  resolved=$(cd "$WORK" && docker compose config --format json 2>/dev/null |
    jq -r '.services.minecraft | "image=\(.image)", "ports=\([.ports[] | "\(.host_ip):\(.published)/\(.protocol)"] | join(","))", "eula=\(.environment.EULA)"')
  printf '%s\n' "$resolved" | sed 's/^/    | /'
  OUT=$resolved
  if [ -n "$image" ] && has "image=$image"; then pass "image equals the pin"; else fail "image does not equal the pin"; fi
  if printf '%s\n' "$resolved" | grep -qx 'ports=127.0.0.1:25565/tcp'; then
    pass "only the Java port is published, on loopback"
  else
    fail "unexpected published ports"
  fi
  if printf '%s\n' "$resolved" | grep -qx 'eula=FALSE'; then pass "EULA is not accepted by default"; else fail "unexpected EULA value"; fi

  local java_major
  java_major=$(sed -n 's/^JAVA_MAJOR=//p' "$WORK/config/versions.env")
  step "Pinned image: ARM64 and Java ${java_major:-(not pinned)}"
  if docker image inspect "$image" >/dev/null 2>&1; then
    LABEL="docker image inspect (platform)"; run docker image inspect "$image" --format '{{.Os}}/{{.Architecture}}'
    if [ "$OUT" = "linux/arm64" ]; then pass "image is linux/arm64"; else fail "image platform is not linux/arm64"; fi
    LABEL="java -version in a throwaway container (no network)"
    run docker run --rm --pull never --network none --entrypoint java "$image" -version
    if [ "$RC" -eq 0 ] && [ -n "$java_major" ] &&
      printf '%s\n' "$OUT" | grep -qE "version \"${java_major}[.\"]"; then
      pass "Java $java_major"
    else
      fail "the pinned Java version was not confirmed (exit $RC)"
    fi
  else
    skip "the pinned image is not on this Mac, and this script does not download it"
    printf '  To download it: docker pull --platform linux/arm64 %s\n' "$image"
  fi

  step "Profile writing (make profile) on a throwaway profile"
  LABEL="make profile"; run in_work profile
  if [ "$RC" -eq 0 ] && [ -f "$WORK/config/site-profile.md" ]; then pass "profile created"; else fail "make profile (exit $RC)"; fi
  if [ -f "$WORK/config/site-profile.md" ]; then
    sed -i '' 's/^| Mac role |.*/| Mac role | development |/' "$WORK/config/site-profile.md"
  fi

  step "Readiness report passes (make preflight)"
  LABEL="make preflight"; run in_work preflight
  if [ "$RC" -eq 0 ] && has "Result: READY"; then pass "preflight is READY"; else fail "preflight did not pass (exit $RC)"; fi

  step "Failure case: a required setting is missing"
  change_env MC_HEAP_SIZE ""
  LABEL="make preflight, without MC_HEAP_SIZE"; run in_work preflight
  if [ "$RC" -ne 0 ] && has "Required setting MC_HEAP_SIZE is missing"; then
    pass "preflight fails and names the setting (the FAIL above is expected)"
  else
    fail "preflight did not report the missing setting"
  fi
  restore_env

  step "Failure case: a port open to all interfaces"
  change_env MC_BIND_ADDRESS "MC_BIND_ADDRESS=0.0.0.0"
  LABEL="make preflight, with MC_BIND_ADDRESS=0.0.0.0"; run in_work preflight
  if [ "$RC" -ne 0 ] && has "wildcard address"; then
    pass "preflight rejects it (the FAIL above is expected)"
  else
    fail "preflight accepted a wildcard bind address"
  fi
  restore_env

  step "Failure case: Compose without an RCON password"
  change_env RCON_PASSWORD "RCON_PASSWORD="
  LABEL="make config, with an empty RCON_PASSWORD"; run in_work config
  if [ "$RC" -ne 0 ] && has "RCON_PASSWORD"; then
    pass "make config fails and names the setting (the error above is expected)"
  else
    fail "make config accepted an empty password"
  fi
  restore_env

  step "Nothing was started"
  docker_objects >"$TMP/objects.after"
  if cmp -s "$TMP/objects.before" "$TMP/objects.after"; then
    pass "Docker containers, volumes, and networks are unchanged"
  else
    diff "$TMP/objects.before" "$TMP/objects.after" | sed -n 's/^[<>]/    | &/p'
    fail "Docker objects changed during the run (another Docker task can also cause this)"
  fi

  summary
}

summary() {
  printf '\n=== Summary: %d passed, %d failed, %d skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
  if [ "$FAILED" -ne 0 ]; then
    printf 'Result: FAIL\n'
  elif [ "$SKIPPED" -ne 0 ]; then
    printf 'Result: INCOMPLETE (a check was skipped, so this is not a pass)\n'
  else
    printf 'Result: PASS\n'
  fi
}

# main runs in the pipeline's subshell, so its status travels through a file.
{
  main
  printf '%s\n' "$((FAILED + SKIPPED))" >"$TMP/not-passed"
} 2>&1 | tee "$RESULT"

status=0
[ "$(cat "$TMP/not-passed" 2>/dev/null)" = "0" ] || status=1
if [ -s "$TMP/password" ] && grep -qFf "$TMP/password" "$RESULT"; then
  rm -f "$RESULT"
  echo "FAIL: the throwaway password appeared in the output; the results file was deleted." >&2
  exit 1
fi
printf '\nResults saved to %s\n' "$RESULT_REL"
exit "$status"

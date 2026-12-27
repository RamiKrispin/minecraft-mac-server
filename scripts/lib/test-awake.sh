# shellcheck shell=bash
# For the long test runs only. A Mac that sleeps in the middle of one makes the
# tests fail that wait for a server, although nothing is wrong. Source it.
#
#   keep_awake           no sleep for lack of use while the calling script runs.
#                        A closed lid still puts the Mac to sleep.
#   slept_since START    true if the Mac went to sleep after START
#                        ("2026-12-31 23:59:59", local time).

keep_awake() {
  # In a subshell of its own, so that a plain "wait" does not wait for it.
  (caffeinate -i -w $$ </dev/null >/dev/null 2>&1 &)
}
slept_since() {
  pmset -g log 2>/dev/null |
    awk -v start="$1" '/Entering Sleep state/ && ($1 " " $2) >= start { n = 1 } END { exit !n }'
}

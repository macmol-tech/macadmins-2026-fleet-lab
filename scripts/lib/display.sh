#!/usr/bin/env bash
# display.sh - what the lab scripts print, in the style of fleetlab.sh:
#
#   ==> what is happening now
#    ok what succeeded
#       a detail under the line above
#   warning: something to look at, the script carries on
#   error: what failed
#
# The markers are coloured like fleetlab.sh's (blue ==>, green ok, red error:)
# when the output is a terminal. Piped output and the log file stay plain:
# every line also goes to the file named in displayLog, with the time in front
# unless displayLogStamp is "no". Source this file; do not run it.

displayLog="${displayLog:-}"
displayLogStamp="${displayLogStamp:-yes}"

writeDisplayLog() {
  [[ -n "$displayLog" ]] || return 0
  if [[ "$displayLogStamp" == "yes" ]]; then
    printf '[%s] %s\n' "$(date +%H:%M:%S)" "$1" >> "$displayLog"
  else
    printf '%s\n' "$1" >> "$displayLog"
  fi
}

# Print a marker in colour on a terminal, plain anywhere else.
# showMarker <file descriptor> <colour code> <marker> <text>
showMarker() {
  if [[ -t "$1" ]]; then
    printf '\033[1;%sm%s\033[0m %s\n' "$2" "$3" "$4" >&"$1"
  else
    printf '%s %s\n' "$3" "$4" >&"$1"
  fi
}

say()     { showMarker 1 34 '==>' "$*"; writeDisplayLog "==> $*"; }
ok()      { showMarker 1 32 ' ok' "$*"; writeDisplayLog " ok $*"; }
detail()  { printf '    %s\n' "$*"; writeDisplayLog "    $*"; }
warn()    { showMarker 2 33 'warning:' "$*"; writeDisplayLog "warning: $*"; }
problem() { showMarker 2 31 'error:' "$*"; writeDisplayLog "error: $*"; }
die()     { problem "$*"; exit 1; }

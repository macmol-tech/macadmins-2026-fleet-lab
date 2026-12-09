#!/usr/bin/env bash
# version.sh - comparing Fleet versions and finding the newest release of one
# major line.
#
# Fleet 5 is a major release with breaking changes, and the image tag "latest"
# moves to it on its own. Fleet's upgrade guide asks for the newest Fleet 4
# first, then Fleet 5 (https://fleetdm.com/guides/upgrade-to-fleet-5). These
# functions let the scripts tell a major step from a minor one, refuse to go
# down a version, and find the release to stop at on the way.
# Source this file; do not run it.

fleetUpgradeGuide="https://fleetdm.com/guides/upgrade-to-fleet-5"

# versionMajor <version>: the first number of a version, empty if it is not a number.
versionMajor() {
  local majorPart="${1%%.*}"
  if [[ "$majorPart" =~ ^[0-9]+$ ]]; then printf '%s' "$majorPart"; fi
}

# versionIsNewer <a> <b>: true when a is a higher version than b (1.2.3 form).
versionIsNewer() {
  local aMajor aMinor aPatch bMajor bMinor bPatch versionPart
  IFS=. read -r aMajor aMinor aPatch <<< "$1"
  IFS=. read -r bMajor bMinor bPatch <<< "$2"
  for versionPart in "$aMajor" "$aMinor" "$aPatch" "$bMajor" "$bMinor" "$bPatch"; do
    [[ "$versionPart" =~ ^[0-9]+$ ]] || return 1
  done
  if (( 10#$aMajor != 10#$bMajor )); then (( 10#$aMajor > 10#$bMajor )); return; fi
  if (( 10#$aMinor != 10#$bMinor )); then (( 10#$aMinor > 10#$bMinor )); return; fi
  (( 10#$aPatch > 10#$bPatch ))
}

# newestFleetInMajor <major>: the highest Fleet release of that major line,
# empty if it cannot be read. It asks the Fleet repository for its tags (git
# has no request limit there) and falls back to the fleetctl versions on npm,
# which are published with every Fleet release.
newestFleetInMajor() {
  local wantedMajor="$1" versionList=""
  if xcode-select -p >/dev/null 2>&1; then
    versionList="$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags --refs https://github.com/fleetdm/fleet.git "refs/tags/fleet-v$wantedMajor.*" 2>/dev/null \
      | grep -oE 'fleet-v[0-9]+\.[0-9]+\.[0-9]+$' | sed -e 's/^fleet-v//' || true)"
  fi
  if [[ -z "$versionList" ]]; then
    versionList="$(curl -fsSL --max-time 30 https://registry.npmjs.org/fleetctl 2>/dev/null \
      | grep -oE '"version":"[0-9]+\.[0-9]+\.[0-9]+"' | cut -d'"' -f4 || true)"
  fi
  printf '%s\n' "$versionList" | awk -F. -v wantedMajor="$wantedMajor" '$1 == wantedMajor' \
    | sort -u -t. -k1,1n -k2,2n -k3,3n | tail -1
}

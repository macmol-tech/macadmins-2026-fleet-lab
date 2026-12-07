#!/usr/bin/env bash
# github.sh - finding a release on GitHub without its API.
#
# api.github.com gives one address 60 anonymous requests an hour and answers
# 403 after that. Every device behind a home or office router shares that
# address, so a lab build can run into the limit. The release pages have no
# such limit, and these two functions read them instead.
# Source this file; do not run it.

# latestReleaseTag <owner/repo>: the tag of the newest release, empty if it cannot be read.
latestReleaseTag() {
  curl -fsSI --max-time 15 "https://github.com/$1/releases/latest" 2>/dev/null \
    | tr -d '\r' | awk 'tolower($1) == "location:" {print $2}' \
    | sed -E 's#^.*/releases/tag/##' | tail -1 || true
}

# releasePkgUrl <owner/repo> <tag> [pattern]: the download address of the first
# installer package of that release whose address matches the pattern (any
# package without one), empty if there is none.
releasePkgUrl() {
  local namePattern="${3:-.}"
  curl -fsSL --max-time 30 "https://github.com/$1/releases/expanded_assets/$2" 2>/dev/null \
    | grep -o "href=\"/$1/releases/download/[^\"]*\\.pkg\"" | cut -d'"' -f2 \
    | grep -E "$namePattern" | head -1 | sed -e 's#^#https://github.com#' || true
}

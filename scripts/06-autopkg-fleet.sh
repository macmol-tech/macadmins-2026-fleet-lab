#!/usr/bin/env bash
# 06-autopkg-fleet.sh
#
# Sets up AutoPkg with the community FleetImporter processor, following
# https://fleetdm.com/guides/autopkg-with-fleet and https://github.com/autopkg/fleet-recipes
#
# Two modes, as in the guide:
#   direct (default)  AutoPkg uploads the package to Fleet through the API
#   --gitops          AutoPkg uploads to the S3 staging bucket, then opens a pull
#                     request in your Fleet GitOps repository
#
# What it does, in order:
#   1. Checks git and AutoPkg (downloads AutoPkg from its GitHub releases and installs it if you agree)
#   2. Adds the recipe repositories (recipes and fleet-recipes; --all-parents adds the rest)
#   3. Writes the Fleet settings to the AutoPkg preferences and asks for the API token
#   4. --gitops only: installs the GitHub CLI with Homebrew if it is missing and
#      signs you in ('gh auth login', in your browser); offers its login as
#      AutoPkg's GitHub token; lists the repository's two Actions secrets and
#      offers to set a missing one. Also:
#      installs boto3, writes the AWS settings from logs/s3-state.txt,
#      creates an access key for the AutoPkg IAM user, asks for the GitHub token
#   5. Creates a recipe override for a first recipe (Google Chrome)
#   6. --gitops only: checks the GitOps repository (base branch, fleet file at the
#      repository root, a usable packages list, token access to pull requests,
#      and on Fleet 5 the YAML keys that Fleet 5 renamed)
#   7. Prints the command to run. It does not upload anything by itself.
#
# Lessons from the first real run (2026-11-18) that the checks now cover:
#   - Cloudflare's Browser Integrity Check answers FleetImporter (a Python client)
#     with "403 error code: 1010", while curl with the same token gets 200.
#   - Uploads through Cloudflare stop at 100 MB on the Free plan. Google Chrome
#     is about 360 MB, so it needs --gitops.
#   - FleetImporter needs the Fleet GitOps files at the repository root, on an
#     existing base branch, and "packages: []" instead of an empty "packages:".
#
# Fleet 5 (https://fleetdm.com/guides/upgrade-to-fleet-5) renamed teams to
# fleets in the API. A FleetImporter that still sends team_id and calls the
# /teams and /global/policies endpoints cannot upload in direct mode on Fleet 5.
# The script reads the server's version and the FleetImporter in fleet-recipes
# and says so before anything runs. GitOps mode does not call the Fleet API
# from AutoPkg (it writes to S3 and opens a pull request), so it keeps working.
#
# Usage:
#   scripts/06-autopkg-fleet.sh
#   scripts/06-autopkg-fleet.sh --gitops --repo-url https://github.com/OWNER/REPO.git
#   scripts/06-autopkg-fleet.sh --check          report only, change nothing
#   scripts/06-autopkg-fleet.sh --fleet-id 3     fleet ID for direct mode, default 0 (--team-id is the same)
#   scripts/06-autopkg-fleet.sh --all-parents    add every parent recipe repository
#   scripts/06-autopkg-fleet.sh --new-tokens     ask for the tokens again
#   scripts/06-autopkg-fleet.sh --profile NAME   AWS CLI profile with admin rights (--gitops)
#
# Secrets: you type the tokens yourself and they are not shown. FleetImporter reads
# them from the AutoPkg preferences (~/Library/Preferences/com.github.autopkg.plist),
# where they are stored unencrypted, so that file is set to be readable by you only.
# Safe to re-run. Run it from Terminal on the Mac that runs the lab.

set -euo pipefail

prefDomain="com.github.autopkg"
prefFile="$HOME/Library/Preferences/$prefDomain.plist"
recipeId="${RECIPE_ID:-com.github.fleet.GoogleChrome}"
# The AutoPkg version installed when AutoPkg is missing. 2.9.0 is the one this
# lab ran on. AutoPkg 3 checks recipes more strictly and has not run here;
# AUTOPKG_VERSION=latest installs the newest release instead.
autopkgWanted="${AUTOPKG_VERSION:-2.9.0}"
repoDir="$HOME/Library/AutoPkg/RecipeRepos/com.github.autopkg.fleet-recipes"
overrideDir="$HOME/Library/AutoPkg/RecipeOverrides"
autopkgPython="/Library/AutoPkg/Python3/Python.framework/Versions/Current/bin/python3"
awsProfile="${AWS_PROFILE:-}"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
logDir="$projectDir/logs"
stateFile="$logDir/s3-state.txt"
timeStamp="$(date +%Y%m%d-%H%M%S)"
logFile="$logDir/06-autopkg-$timeStamp.log"
checkOnly=no
gitopsMode=no
recipeRunFailed=no
directModeBroken=no
serverVersion=""
serverMajor=""
ghReady=no
allParents=no
newTokens=no
teamId="0"
gitopsRepoUrl=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)       checkOnly=yes ;;
    --gitops)      gitopsMode=yes ;;
    --all-parents) allParents=yes ;;
    --new-tokens)  newTokens=yes ;;
    --fleet-id|--team-id) shift; teamId="${1:?--fleet-id needs a number}" ;;
    --repo-url)    shift; gitopsRepoUrl="${1:?--repo-url needs a value}" ;;
    --profile)     shift; awsProfile="${1:?--profile needs a value}" ;;
    *) echo "Unknown option: $1 (see the usage notes at the top of this script)"; exit 2 ;;
  esac
  shift
done

mkdir -p "$logDir"

# shellcheck source=lib/display.sh
source "$projectDir/scripts/lib/display.sh"
displayLog="$logFile"
# shellcheck source=lib/settings.sh
source "$projectDir/scripts/lib/settings.sh"
loadLabSettings
# shellcheck source=lib/github.sh
source "$projectDir/scripts/lib/github.sh"
# shellcheck source=lib/version.sh
source "$projectDir/scripts/lib/version.sh"
[[ -n "$publicHostname" ]] || die "This lab has no public hostname yet. Run 02-cloudflare-tunnel.sh first."
fleetUrl="https://$publicHostname"

prefValue() {
  defaults read "$prefDomain" "$1" 2>/dev/null || true
}

prefIsSet() {
  defaults read "$prefDomain" "$1" >/dev/null 2>&1
}

setPref() {
  defaults write "$prefDomain" "$1" "$2"
}

stateValue() {
  grep -E "^$1:" "$stateFile" 2>/dev/null | head -1 | sed -e "s/^$1: *//" || true
}

# Ask for a secret without showing it, and store it in the AutoPkg preferences.
askSecretPref() {
  local prefKey="$1" promptText="$2" secretValue=""
  if prefIsSet "$prefKey" && [[ "$newTokens" != "yes" ]]; then
    ok "$prefKey is already set. Keeping it (use --new-tokens to replace it)."
    return
  fi
  read -r -s -p "$promptText (input hidden, Enter to skip): " secretValue
  echo
  if [[ -z "$secretValue" ]]; then
    detail "$prefKey skipped. Set it later by re-running this script."
    return
  fi
  setPref "$prefKey" "$secretValue"
  ok "$prefKey stored"
}

# Call the Fleet API with the stored token without putting the token on a command line.
fleetApi() {
  local apiPath="$1"; shift
  printf 'header = "Authorization: Bearer %s"\n' "$(prefValue FLEET_API_TOKEN)" \
    | curl -s --max-time 15 -K - "$@" "$fleetUrl$apiPath" || true
}

# The Fleet server's version as the API reports it, empty if it cannot be read.
fleetServerVersion() {
  fleetApi /api/v1/fleet/version | grep -oE '"version": *"[0-9]+\.[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
}

# True when the FleetImporter in fleet-recipes still talks to Fleet the Fleet 4
# way: team_id in its upload form, or the /teams and /global/policies paths.
fleetImporterUsesTeamApi() {
  local processorFile="$repoDir/FleetImporter/FleetImporter.py"
  [[ -f "$processorFile" ]] || return 1
  grep -q -E 'write_field\("team_id"|/fleet/teams/|/fleet/global/policies' "$processorFile"
}

# The Fleet 4 key names that Fleet 5 no longer accepts, as found in a GitOps
# YAML file. Prints "old -> new" lines, nothing when the file is clean.
renamedYamlKeys() {
  local keyPair oldKey
  for keyPair in 'team_settings:settings' 'macos_settings:apple_settings' 'macos_setup:setup_experience' \
                 'custom_settings:configuration_profiles' 'apple_business_manager:apple_business'; do
    oldKey="${keyPair%%:*}"
    if grep -q -E "^[[:space:]]*(-[[:space:]]+)?$oldKey:" <<< "$1"; then
      printf '%s -> %s\n' "$oldKey" "${keyPair#*:}"
    fi
  done
}

# Call the GitHub API with the stored token without putting the token on a command line.
# Usage: githubApi <accept media type> <api path> [curl options]
githubApi() {
  local acceptType="$1" apiPath="$2"; shift 2
  printf 'header = "Authorization: Bearer %s"\nheader = "Accept: %s"\n' "$(prefValue FLEET_GITOPS_GITHUB_TOKEN)" "$acceptType" \
    | curl -s --max-time 15 -K - "$@" "https://api.github.com$apiPath" || true
}

# Read a plain "key: value" line from the recipe override (empty if the key is absent).
overrideValue() {
  grep -E "^ *$1:" "$overrideFile" 2>/dev/null | head -1 \
    | sed -E -e "s/^ *$1: *//" -e "s/ *#.*$//" -e "s/^['\"]//" -e "s/['\"]$//" || true
}

# True when the fleet file has a "packages:" key with nothing under it, which
# YAML reads as null. A list may sit on the same line ("packages: []") or on the
# lines below ("- path: ..."); blank lines and comments in between do not count.
packagesListEmpty() {
  awk '
    found && /^[[:space:]]*(#.*)?$/ { next }
    found { if ($0 ~ /^[[:space:]]*-[[:space:]]/ || $0 ~ /^[[:space:]]*-$/) isEmpty = 0; exit }
    /^[[:space:]]*packages:[[:space:]]*(#.*)?$/ { found = 1; isEmpty = 1 }
    END { if (found && isEmpty) exit 0; exit 1 }
  ' <<< "$1"
}

awsCmd() {
  local awsRegion; awsRegion="$(stateValue awsRegion)"
  if [[ -n "$awsProfile" ]]; then
    aws --profile "$awsProfile" --region "$awsRegion" "$@"
  else
    aws --region "$awsRegion" "$@"
  fi
}

# ---------------------------------------------------------------- check ---
if [[ "$checkOnly" == "yes" ]]; then
  detail "AutoPkg: $(autopkg version 2>/dev/null || echo 'not installed')"
  detail "Recipe repositories:"
  (autopkg repo-list 2>/dev/null || true) | sed 's/^/  /' | tee -a "$logFile"
  for prefKey in FLEET_API_BASE FLEET_TEAM_ID AWS_S3_BUCKET AWS_CLOUDFRONT_DOMAIN AWS_DEFAULT_REGION FLEET_GITOPS_REPO_URL; do
    detail "  $prefKey: $(prefValue "$prefKey")"
  done
  for prefKey in FLEET_API_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY FLEET_GITOPS_GITHUB_TOKEN; do
    if prefIsSet "$prefKey"; then detail "  $prefKey: set"; else detail "  $prefKey: not set"; fi
  done
  detail "Overrides in $overrideDir:"
  (ls "$overrideDir" 2>/dev/null || true) | sed 's/^/  /' | tee -a "$logFile"
  if prefIsSet FLEET_API_TOKEN; then
    detail "Fleet API with the stored token: HTTP $(fleetApi /api/v1/fleet/me -o /dev/null -w '%{http_code}')"
    serverVersion="$(fleetServerVersion)"
    detail "Fleet server version: ${serverVersion:-unknown}"
    serverMajor="$(versionMajor "$serverVersion")"
    if [[ -n "$serverMajor" ]] && (( serverMajor >= 5 )) && fleetImporterUsesTeamApi; then
      detail "FleetImporter in fleet-recipes still uses the Fleet 4 API (team_id). Direct mode cannot upload to Fleet $serverMajor with it; GitOps mode can."
    fi
  fi
  exit 0
fi

# ---------------------------------------------------------------- tools ---
say "git and AutoPkg"
xcode-select -p >/dev/null 2>&1 || die "The Xcode Command Line Tools are missing (AutoPkg needs git). Install them with: xcode-select --install"
if ! command -v autopkg >/dev/null 2>&1 && [[ -x /usr/local/bin/autopkg ]]; then
  PATH="$PATH:/usr/local/bin"
fi
if ! command -v autopkg >/dev/null 2>&1; then
  # AutoPkg comes as an installer package from its GitHub releases. Homebrew has no cask for it.
  releasesPage="https://github.com/autopkg/autopkg/releases"
  if [[ "$autopkgWanted" == "latest" ]]; then
    releaseApi="https://api.github.com/repos/autopkg/autopkg/releases/latest"
  else
    releaseApi="https://api.github.com/repos/autopkg/autopkg/releases/tags/v$autopkgWanted"
  fi
  pkgUrl="$(curl -fsSL --max-time 30 "$releaseApi" 2>/dev/null \
    | grep -o '"browser_download_url": *"[^"]*\.pkg"' | head -1 | cut -d'"' -f4 || true)"
  # The GitHub API answers 403 once an address has used up its anonymous
  # requests. The release page lists the same installer without that limit.
  if [[ -z "$pkgUrl" ]]; then
    if [[ "$autopkgWanted" == "latest" ]]; then
      autopkgTag="$(latestReleaseTag autopkg/autopkg)"
    else
      autopkgTag="v$autopkgWanted"
    fi
    if [[ -n "$autopkgTag" ]]; then
      pkgUrl="$(releasePkgUrl autopkg/autopkg "$autopkgTag")"
    fi
  fi
  case "$pkgUrl" in
    https://github.com/autopkg/autopkg/releases/download/*) ;;
    *) die "AutoPkg is not installed, and its $autopkgWanted installer could not be found on GitHub. Download it from $releasesPage, install it, then re-run." ;;
  esac
  pkgName="$(basename "$pkgUrl")"
  detail "AutoPkg is not installed. Installer: $pkgUrl"
  read -r -p "Download $pkgName and install it (asks for your admin password)? [y/N] " answer
  [[ "$answer" =~ ^[Yy]$ ]] || die "Install AutoPkg from $releasesPage, then re-run."
  downloadDir="$(mktemp -d)"
  curl -fL --max-time 600 "$pkgUrl" -o "$downloadDir/$pkgName" \
    || die "Could not download $pkgUrl. Download it in the browser, install it, then re-run."
  detail "$pkgName sha256: $(shasum -a 256 "$downloadDir/$pkgName" | awk '{print $1}')"
  sudo installer -pkg "$downloadDir/$pkgName" -target / 2>&1 | tee -a "$logFile" \
    || die "The AutoPkg installer did not finish. See the lines above. The package is in $downloadDir."
  rm -f "$downloadDir/$pkgName"
  rmdir "$downloadDir" 2>/dev/null || true
  hash -r
  if ! command -v autopkg >/dev/null 2>&1 && [[ -x /usr/local/bin/autopkg ]]; then
    PATH="$PATH:/usr/local/bin"
  fi
  command -v autopkg >/dev/null 2>&1 || die "The installer ran, but 'autopkg' is still not found. Open a new Terminal window and re-run."
fi
autopkgVersion="$(autopkg version 2>/dev/null || true)"
ok "AutoPkg $autopkgVersion (the guide needs 2.3 or later)"
versionMajor="${autopkgVersion%%.*}"
versionRest="${autopkgVersion#*.}"
versionMinor="${versionRest%%.*}"
if [[ "$versionMajor" =~ ^[0-9]+$ && "$versionMinor" =~ ^[0-9]+$ ]]; then
  if (( versionMajor < 2 || (versionMajor == 2 && versionMinor < 3) )); then
    die "AutoPkg $autopkgVersion is too old. Install a newer release from https://github.com/autopkg/autopkg/releases, then re-run."
  fi
fi

# ---------------------------------------------------------------- repos ---
say "Recipe repositories"
autopkg repo-add recipes fleet-recipes 2>&1 | tee -a "$logFile" || die "autopkg repo-add failed. See the lines above."
[[ -d "$repoDir" ]] || die "fleet-recipes was not added (expected $repoDir)."
if [[ "$allParents" == "yes" ]]; then
  parentRepos="$(grep -E '^autopkg repo-add ' "$repoDir/PARENT_RECIPE_DEPENDENCIES.md" | awk '{print $3}' | sort -u | tr '\n' ' ')"
  say "Adding every parent repository: $parentRepos"
  # shellcheck disable=SC2086
  autopkg repo-add $parentRepos 2>&1 | tee -a "$logFile" || warn "Some parent repositories could not be added. See the lines above."
else
  detail "Only 'recipes' and 'fleet-recipes' were added, which covers Google Chrome. Other recipes need more parents: re-run with --all-parents, or see $repoDir/PARENT_RECIPE_DEPENDENCIES.md"
fi

# ---------------------------------------------------------------- fleet ---
say "Fleet settings"
setPref FLEET_API_BASE "$fleetUrl"
setPref FLEET_TEAM_ID "$teamId"
detail "FLEET_API_BASE=$fleetUrl  FLEET_TEAM_ID=$teamId (FleetImporter's name for the fleet ID)"
detail "The Fleet API token should belong to an API-only user with the maintainer role."
detail "Create one with:  fleetctl user create --name autopkg --email autopkg@$publicHostname --api-only --global-role maintainer"
askSecretPref FLEET_API_TOKEN "Fleet API token"
if prefIsSet FLEET_API_TOKEN; then
  tokenCode="$(fleetApi /api/v1/fleet/me -o /dev/null -w '%{http_code}')"
  if [[ "$tokenCode" == "200" ]]; then
    ok "The token works against $fleetUrl"
    licenseTier="$(fleetApi /api/v1/fleet/config | grep -o '"tier": *"[^"]*"' | head -1 | cut -d'"' -f4 || true)"
    detail "Fleet licence tier: ${licenseTier:-unknown}"
    if [[ "$licenseTier" == "free" ]]; then
      say "Note: custom packages are a Fleet Premium feature. Uploads will be refused until a licence or trial key is set in ~/fleet-lab/.env."
    fi
    serverVersion="$(fleetServerVersion)"
    serverMajor="$(versionMajor "$serverVersion")"
    detail "Fleet server version: ${serverVersion:-unknown}"
    if [[ -n "$serverMajor" ]] && (( serverMajor >= 5 )); then
      if fleetImporterUsesTeamApi; then
        directModeBroken=yes
        if [[ "$gitopsMode" == "yes" ]]; then
          detail "FleetImporter in fleet-recipes still uses the Fleet 4 API (team_id). GitOps mode does not call the Fleet API, so this run is not affected."
          detail "Its automatic_update policies in direct mode, and direct mode itself, will not work on Fleet $serverMajor until fleet-recipes is updated."
        else
          problem "FleetImporter in fleet-recipes still uses the Fleet 4 API: it sends team_id and calls /teams and /global/policies. Fleet $serverMajor answers those with 422 or 410, so direct mode cannot upload."
          detail "Use GitOps mode, which does not go through the Fleet API: $0 --gitops --repo-url https://github.com/OWNER/REPO.git"
          detail "Or check for a newer FleetImporter: autopkg repo-update fleet-recipes, then run this script again."
          detail "The renamed endpoints and fields: $fleetUpgradeGuide"
        fi
      else
        ok "FleetImporter in fleet-recipes no longer uses the Fleet 4 team API"
      fi
    fi
  else
    problem "$fleetUrl/api/v1/fleet/me answered $tokenCode with this token. Re-run with --new-tokens to replace it."
  fi
fi
# The check above uses curl. FleetImporter is a Python client, and Cloudflare can
# treat the two differently, so ask once more with Python's user agent.
pythonClientCode="$(curl -s --max-time 15 -o /dev/null -w '%{http_code}' -A 'Python-urllib/3.10' "$fleetUrl/healthz" || true)"
if [[ "$pythonClientCode" == "200" ]]; then
  ok "$fleetUrl also answers a Python client"
else
  problem "$fleetUrl answers $pythonClientCode to a Python client. FleetImporter will fail with '403 error code: 1010' in direct mode."
  detail "Turn off Cloudflare's Browser Integrity Check for $publicHostname (Security > Settings, configuration rule), then re-run."
fi

# --------------------------------------------------------------- gitops ---
if [[ "$gitopsMode" == "yes" ]]; then
  say "GitOps mode: boto3, AWS and GitHub settings"
  [[ -f "$stateFile" ]] || die "$stateFile not found. Run 05-aws-s3-storage.sh first."
  stagingBucket="$(stateValue autopkgBucket)"
  stagingDomain="$(stateValue autopkgCloudFrontDomain)"
  stagingUser="$(stateValue autopkgUser)"
  stagingRegion="$(stateValue awsRegion)"
  [[ -n "$stagingBucket" && "$stagingBucket" != "none" ]] || die "The stack has no AutoPkg staging bucket. Re-run 05-aws-s3-storage.sh without --no-staging."

  [[ -x "$autopkgPython" ]] || die "AutoPkg's Python was not found at $autopkgPython."
  if "$autopkgPython" -c 'import boto3' 2>/dev/null; then
    ok "boto3 is already available to AutoPkg's Python"
  else
    say "Installing boto3 for AutoPkg's Python"
    "$autopkgPython" -m pip install "boto3>=1.18.0" 2>&1 | tee -a "$logFile"
    "$autopkgPython" -c 'import boto3' 2>/dev/null || die "boto3 still cannot be imported by $autopkgPython."
  fi

  setPref AWS_S3_BUCKET "$stagingBucket"
  setPref AWS_CLOUDFRONT_DOMAIN "$stagingDomain"
  setPref AWS_DEFAULT_REGION "$stagingRegion"
  detail "AWS_S3_BUCKET=$stagingBucket  AWS_CLOUDFRONT_DOMAIN=$stagingDomain  AWS_DEFAULT_REGION=$stagingRegion"

  # FleetImporter takes the AWS key from the AutoPkg preferences only; it does not read ~/.aws/credentials.
  command -v aws >/dev/null 2>&1 || die "The AWS CLI is needed to create the AutoPkg access key. Run 05-aws-s3-storage.sh first."
  existingKeyId="$(prefValue AWS_ACCESS_KEY_ID)"
  activeKeyIds="$(awsCmd iam list-access-keys --user-name "$stagingUser" \
    --query 'AccessKeyMetadata[?Status==`Active`].AccessKeyId' --output text 2>/dev/null || true)"
  allKeyCount="$(awsCmd iam list-access-keys --user-name "$stagingUser" \
    --query 'length(AccessKeyMetadata)' --output text 2>/dev/null || echo 0)"
  if [[ -n "$existingKeyId" ]] && prefIsSet AWS_SECRET_ACCESS_KEY && grep -qw "$existingKeyId" <<< "$activeKeyIds"; then
    ok "The AWS key in the AutoPkg preferences (ending ${existingKeyId: -4}) is active. Keeping it."
  else
    if [[ "$allKeyCount" -ge 2 ]]; then
      die "IAM user $stagingUser already has two access keys, the AWS maximum. Delete one in the IAM console, then re-run."
    fi
    newKey="$(awsCmd iam create-access-key --user-name "$stagingUser" \
      --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text)" \
      || die "Could not create an access key for $stagingUser. The AWS session has probably ended: run aws login, then re-run this script (use --profile NAME if needed)."
    newKeyId="$(awk '{print $1}' <<< "$newKey")"
    setPref AWS_ACCESS_KEY_ID "$newKeyId"
    setPref AWS_SECRET_ACCESS_KEY "$(awk '{print $2}' <<< "$newKey")"
    unset newKey
    ok "New AWS access key (ending ${newKeyId: -4}) stored in the AutoPkg preferences"
  fi

  if [[ -n "$gitopsRepoUrl" ]]; then
    setPref FLEET_GITOPS_REPO_URL "$gitopsRepoUrl"
  fi
  if prefIsSet FLEET_GITOPS_REPO_URL; then
    detail "FLEET_GITOPS_REPO_URL=$(prefValue FLEET_GITOPS_REPO_URL)"
  else
    detail "FLEET_GITOPS_REPO_URL is not set. Re-run with --repo-url https://github.com/OWNER/REPO.git once the GitOps repository exists."
  fi

  # The GitHub CLI signs you in to GitHub once, in the browser. Its login can then
  # serve as AutoPkg's token, and further down it lists and sets the repository's
  # Actions secrets. The script goes on without it if it cannot be installed.
  say "GitHub CLI"
  if ! command -v gh >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
      say "Installing the GitHub CLI with Homebrew"
      brew install gh 2>&1 | tee -a "$logFile" || warn "Homebrew could not install the GitHub CLI."
    else
      warn "The GitHub CLI is not installed and Homebrew is not on PATH."
    fi
  fi
  if command -v gh >/dev/null 2>&1; then
    detail "$(gh --version 2>/dev/null | head -1)"
    if ! gh auth status --hostname github.com >/dev/null 2>&1; then
      say "The GitHub CLI is not signed in. Starting 'gh auth login': it shows a one-time code, then your browser opens."
      gh auth login --hostname github.com --git-protocol https --web || true
    fi
    if gh auth status --hostname github.com >/dev/null 2>&1; then
      ghReady=yes
      ok "GitHub CLI signed in to github.com as $(gh api user --jq .login 2>/dev/null || echo 'your account')"
    else
      warn "The GitHub CLI is not signed in. Sign in later with: gh auth login"
    fi
  fi
  if [[ "$ghReady" != "yes" ]]; then
    detail "Going on without the GitHub CLI. The token is asked for below, and the repository secrets are yours to set in the browser."
  fi

  tokenFromGh=no
  if [[ "$ghReady" == "yes" ]] && { ! prefIsSet FLEET_GITOPS_GITHUB_TOKEN || [[ "$newTokens" == "yes" ]]; }; then
    detail "AutoPkg needs a GitHub token to push a branch and open pull requests. The GitHub CLI's login can be that token."
    detail "That login reaches every repository your account can. A fine-grained token can be limited to the GitOps repository."
    answer=""
    read -r -p "Use the GitHub CLI's login as AutoPkg's GitHub token? [y/N] " answer || true
    if [[ "$answer" =~ ^[Yy]$ ]]; then
      ghToken="$(gh auth token --hostname github.com 2>/dev/null || true)"
      if [[ -n "$ghToken" ]]; then
        setPref FLEET_GITOPS_GITHUB_TOKEN "$ghToken"
        tokenFromGh=yes
        ok "FLEET_GITOPS_GITHUB_TOKEN stored from the GitHub CLI's login"
      else
        warn "The GitHub CLI did not hand out a token."
      fi
      unset ghToken
    fi
  fi
  if [[ "$tokenFromGh" != "yes" ]]; then
    detail "The GitHub token needs write access to Contents and Pull requests on the GitOps repository"
    detail "(fine-grained token), or the 'repo' scope (classic token)."
    askSecretPref FLEET_GITOPS_GITHUB_TOKEN "GitHub token"
  fi
else
  say "GitOps mode not requested (re-run with --gitops to add it)"
fi
if [[ -f "$prefFile" ]]; then chmod 600 "$prefFile"; fi

# ------------------------------------------------------------- override ---
say "Recipe override for $recipeId"
mkdir -p "$overrideDir"
findOverride() {
  grep -l -r -F "$recipeId" "$overrideDir" 2>/dev/null | head -1 || true
}
overrideFile="$(findOverride)"
if [[ -z "$overrideFile" ]]; then
  # YAML keeps the override readable; older AutoPkg versions only write plist overrides.
  autopkg make-override --format yaml "$recipeId" 2>&1 | tee -a "$logFile" \
    || autopkg make-override "$recipeId" 2>&1 | tee -a "$logFile" \
    || die "autopkg make-override failed for $recipeId. See the lines above."
  overrideFile="$(findOverride)"
fi
[[ -n "$overrideFile" ]] || die "No override for $recipeId was found in $overrideDir."
detail "Override: $overrideFile"
# The processor reads the lowercase key gitops_mode (the guide writes GITOPS_MODE).
if grep -q -E '^ *gitops_mode:' "$overrideFile"; then
  if [[ "$gitopsMode" == "yes" ]]; then
    sed -i '' -E 's/^( *gitops_mode:) *false *$/\1 true/' "$overrideFile"
  else
    sed -i '' -E 's/^( *gitops_mode:) *true *$/\1 false/' "$overrideFile"
  fi
  detail "$(grep -E '^ *gitops_mode:' "$overrideFile" | sed 's/^ *//')"
else
  warn "The override has no YAML gitops_mode line. Open it and set gitops_mode to $([[ "$gitopsMode" == "yes" ]] && echo true || echo false) by hand."
fi

# ------------------------------------------------------- gitops repo check ---
if [[ "$gitopsMode" == "yes" ]]; then
  say "GitOps repository checks"
  repoUrl="$(prefValue FLEET_GITOPS_REPO_URL)"
  if [[ "$repoUrl" != https://github.com/* ]] || ! prefIsSet FLEET_GITOPS_GITHUB_TOKEN; then
    detail "Skipped: needs a github.com repository URL and a stored GitHub token."
  else
    repoSlug="$(sed -E -e 's#^https://github\.com/##' -e 's#\.git$##' -e 's#/$##' <<< "$repoUrl")"
    baseBranch="$(overrideValue github_repo_base_branch)"
    baseBranch="${baseBranch:-main}"
    teamYamlPath="$(overrideValue FLEET_GITOPS_TEAM_YAML_PATH)"
    teamYamlPath="${teamYamlPath:-fleets/workstations.yml}"
    detail "Repository $repoSlug, base branch $baseBranch, fleet file $teamYamlPath"

    branchCode="$(githubApi application/vnd.github+json "/repos/$repoSlug/branches/$baseBranch" -o /dev/null -w '%{http_code}')"
    if [[ "$branchCode" == "200" ]]; then
      ok "Branch $baseBranch exists"
    else
      problem "Branch $baseBranch answered $branchCode. An empty repository has no branches: push a Fleet GitOps starter first (fleetctl new), from inside the generated folder."
    fi

    teamYamlCode="$(githubApi application/vnd.github.raw+json "/repos/$repoSlug/contents/$teamYamlPath?ref=$baseBranch" -o /dev/null -w '%{http_code}')"
    if [[ "$teamYamlCode" == "200" ]]; then
      ok "$teamYamlPath exists at the repository root"
      teamYaml="$(githubApi application/vnd.github.raw+json "/repos/$repoSlug/contents/$teamYamlPath?ref=$baseBranch")"
      if packagesListEmpty "$teamYaml"; then
        problem "$teamYamlPath has an empty 'packages:' line. FleetImporter stops with \"'NoneType' object is not iterable\". Change it to 'packages: []'."
      else
        ok "$teamYamlPath has a usable packages list"
      fi
      # Fleet 5 refuses the key names Fleet 4 used. The workflow's dry run would
      # say so too, but only after the pull request is open.
      if [[ -n "$serverMajor" ]] && (( serverMajor >= 5 )); then
        oldKeys="$(renamedYamlKeys "$teamYaml")"
        if [[ -n "$oldKeys" ]]; then
          problem "$teamYamlPath still has Fleet 4 key names. Fleet $serverMajor stops on them with an unknown key error. Rename:"
          while IFS= read -r oldKeyLine; do detail "  $oldKeyLine"; done <<< "$oldKeys"
          detail "The full list, with the files to rename (no-team.yml becomes unassigned.yml): $fleetUpgradeGuide"
        else
          ok "$teamYamlPath has none of the key names Fleet $serverMajor renamed"
        fi
        detail "The repository's workflow has to run fleetctl $serverMajor. fleetctl 4 stops with an error against Fleet $serverMajor."
      fi
    else
      problem "$teamYamlPath answered $teamYamlCode on $baseBranch. FleetImporter stops with 'list indices must be integers or slices, not str' when the file is missing."
      detail "Check that the Fleet files sit at the repository root and not in a subfolder, or set FLEET_GITOPS_TEAM_YAML_PATH in the override."
    fi

    pullsCode="$(githubApi application/vnd.github+json "/repos/$repoSlug/pulls?per_page=1" -o /dev/null -w '%{http_code}')"
    if [[ "$pullsCode" == "200" ]]; then
      ok "The token can read pull requests (write access cannot be checked without opening one; it needs Pull requests: Read and write)"
    else
      problem "Pull requests answered $pullsCode with this token. Give the token Contents and Pull requests: Read and write on $repoSlug."
    fi

    # The workflow in the repository needs two Actions secrets. GitHub never shows
    # their values, so the script can tell whether they exist, not what they hold.
    if [[ "$ghReady" == "yes" ]]; then
      secretsRead=yes
      secretList="$(gh secret list --repo "$repoSlug" 2>&1)" || secretsRead=no
      if [[ "$secretsRead" == "no" ]] && grep -qi 'no secrets found' <<< "$secretList"; then
        secretsRead=yes
        secretList=""
      fi
      if [[ "$secretsRead" == "no" ]]; then
        detail "The Actions secrets of $repoSlug could not be listed, which takes admin access to the repository."
        detail "Check FLEET_URL and FLEET_API_TOKEN under Settings, Secrets and variables, Actions."
      else
        if grep -q -E '^FLEET_URL([[:space:]]|$)' <<< "$secretList"; then
          ok "Secret FLEET_URL is set. For this lab it has to hold $fleetUrl; GitHub does not show the value."
        else
          warn "Secret FLEET_URL is missing in $repoSlug. The workflow cannot reach Fleet without it."
          answer=""
          read -r -p "Set FLEET_URL to $fleetUrl in $repoSlug? [y/N] " answer || true
          if [[ "$answer" =~ ^[Yy]$ ]]; then
            if gh secret set FLEET_URL --repo "$repoSlug" --body "$fleetUrl" >> "$logFile" 2>&1; then
              ok "Secret FLEET_URL set"
            else
              problem "Could not set FLEET_URL. The reason is in $logFile."
            fi
          fi
        fi
        if grep -q -E '^FLEET_API_TOKEN([[:space:]]|$)' <<< "$secretList"; then
          ok "Secret FLEET_API_TOKEN is set. It has to be a token of this lab's Fleet; GitHub does not show the value."
        else
          warn "Secret FLEET_API_TOKEN is missing in $repoSlug."
          detail "It is the token of an API-only user with the gitops role. Create one with:"
          detail "  fleetctl user create --name gitops --email gitops@$publicHostname --api-only --global-role gitops"
          answer=""
          read -r -p "Set FLEET_API_TOKEN now? The GitHub CLI asks you to paste the token. [y/N] " answer || true
          if [[ "$answer" =~ ^[Yy]$ ]]; then
            if gh secret set FLEET_API_TOKEN --repo "$repoSlug"; then
              ok "Secret FLEET_API_TOKEN set"
            else
              problem "Could not set FLEET_API_TOKEN."
            fi
          fi
        fi
      fi
    fi
  fi
else
  say "GitOps repository checks not needed in direct mode"
fi

# ------------------------------------------------------------------ run ---
say "Ready"
overrideName="$(basename "$overrideFile")"
if [[ "$gitopsMode" != "yes" && "$directModeBroken" == "yes" ]]; then
  # Offering the run command here would hand over something that is known to fail.
  warn "Direct mode is not offered: the FleetImporter on this Mac cannot upload to Fleet $serverMajor (see the error above)."
  detail "GitOps mode works: $projectDir/scripts/06-autopkg-fleet.sh --gitops --repo-url https://github.com/OWNER/REPO.git"
elif [[ "$gitopsMode" != "yes" && "$recipeId" == "com.github.fleet.GoogleChrome" ]]; then
  # Direct mode sends the whole package through the public address. Offering the
  # run command here would hand over something that is known to fail.
  warn "Direct mode cannot upload Google Chrome. Its package is about 360 MB, and uploads pass through Cloudflare, which cuts request bodies over 100 MB on the Free plan."
  detail "'autopkg run' would build the package and then stop with: urlopen error EOF occurred in violation of protocol"
  detail "Chrome needs GitOps mode. The package then goes to the S3 staging bucket, and Fleet fetches it from CloudFront:"
  detail "  $projectDir/scripts/06-autopkg-fleet.sh --gitops --repo-url https://github.com/OWNER/REPO.git"
  detail "Direct mode works for packages under 100 MB. To set it up for another recipe, put RECIPE_ID=<recipe identifier> in front of this script."
else
  say "The first recipe run (add -vvv to see every step):"
  detail "  cd ~ && autopkg run -v $overrideName"
  detail "Run it by that name, from your home folder. A path into the fleet-recipes folder, such as"
  detail "Google/$overrideName, runs the repository's own recipe. That one is fixed to direct mode and"
  detail "ignores the override this script has just set up."
  if [[ "$gitopsMode" == "yes" ]]; then
    detail "It uploads the package to s3://$stagingBucket/software/<title>/ and opens a pull request in the GitOps repository."
    detail "The pull request changes nothing in Fleet by itself. The repository's workflow applies it after the merge,"
    detail "and needs two repository secrets: FLEET_URL and FLEET_API_TOKEN (an API-only user with the gitops role)."
  else
    detail "It uploads the package to Fleet through $fleetUrl."
    detail "Uploads pass through Cloudflare, which cuts request bodies over 100 MB on the Free plan. Use --gitops for larger packages."
  fi
  answer=""
  read -r -p "Run it now? [y/N] " answer || true
  writeDisplayLog "    Run the recipe now? Answer: ${answer:-none}"
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    say "Running: autopkg run -v $overrideName (from $HOME)"
    if (cd "$HOME" && autopkg run -v "$overrideName") 2>&1 | tee -a "$logFile"; then
      ok "autopkg finished without a failed recipe"
    else
      problem "autopkg reported a failure. The lines above say which processor stopped."
      recipeRunFailed=yes
    fi
  fi
fi
if [[ "$recipeRunFailed" == "yes" ]]; then exit 1; fi
say "Done."

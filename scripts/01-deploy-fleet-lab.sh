#!/usr/bin/env bash
# 01-deploy-fleet-lab.sh
#
# Deploys the Fleet lab on this Mac, following
# https://fleetdm.com/guides/deploy-a-fleet-lab-with-apple-container-and-fleetlab
#
# It first looks for an existing deployment (the fleet-mysql data volume).
#
# When one exists, it keeps everything in place and only upgrades:
#   1. Preflight checks (Apple silicon, macOS 26+)
#   2. Keeps fleetlab.sh, .env and certs/ as they are
#   3. Starts the lab if it is stopped
#   4. Runs 04-update-fleet.sh (database dump, then update). Without --major it
#      stays on the running major line: a Fleet 4 lab goes to the newest Fleet 4
#      and is pinned there. With --major it goes on to the latest release.
#   5. Brings fleetctl to the server's version and rewrites logs/lab-state.txt
#
# When none exists, or with --reset, it deploys a clean lab:
#   1. Preflight checks
#   2. Downloads the current fleetlab.sh next to the one in ~/fleet-lab
#   3. Runs its "reset" (asks you to confirm; deletes Fleet data volumes).
#      If you answer no, the lab's own fleetlab.sh stays exactly as it was.
#   4. Puts the new fleetlab.sh in place and moves the old fleetlab.sh, .env and
#      certs/ into ~/fleet-lab/_backup-<timestamp>/ (nothing is deleted)
#   5. Installs Apple container from its GitHub release page if it is missing
#      (asks first), then runs "fleetlab.sh setup" (asks for your admin password)
#   6. Runs "fleetlab.sh up" and waits for Fleet
#   7. Installs fleetctl through npm, in the version the Fleet server runs, or
#      the newest one of the same major line (fleetctl 4 does not work against
#      Fleet 5). A failure here is reported and does not stop the script.
#   8. Writes a secret-free state summary to <project>/logs/lab-state.txt
#
# Usage:
#   scripts/01-deploy-fleet-lab.sh            upgrade an existing lab, or deploy a first one
#   scripts/01-deploy-fleet-lab.sh --major    upgrade an existing lab across a major release (Fleet 4 to 5)
#   scripts/01-deploy-fleet-lab.sh --reset    wipe the existing lab and deploy a clean one
#
# A clean lab starts on the latest Fleet release, which is Fleet 5 or later.

set -euo pipefail

labDir="${FLEET_LAB_DIR:-$HOME/fleet-lab}"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
logDir="$projectDir/logs"
timeStamp="$(date +%Y%m%d-%H%M%S)"
rawLog="$logDir/.01-deploy-$timeStamp.raw"
logFile="$logDir/01-deploy-$timeStamp.log"
stateFile="$logDir/lab-state.txt"
scriptUrl="https://raw.githubusercontent.com/fleetdm/fleet/refs/heads/main/docs/solutions/apple-container/fleetlab.sh"
resetLab=no
allowMajor=no
newFleetlab=""

for arg in "$@"; do
  case "$arg" in
    --reset) resetLab=yes ;;
    --major) allowMajor=yes ;;
    *) echo "Unknown option: $arg (use --major to cross a major release, --reset to wipe the lab and deploy a clean one)"; exit 2 ;;
  esac
done

mkdir -p "$logDir"
: > "$rawLog"

# shellcheck source=lib/display.sh
source "$projectDir/scripts/lib/display.sh"
displayLog="$rawLog"
# shellcheck source=lib/github.sh
source "$projectDir/scripts/lib/github.sh"

# Record a command's terminal session without breaking its interactive prompts.
runRecorded() {
  detail "run: $*"
  script -q -a "$rawLog" "$@"
}

# Turn the raw typescript into a readable log without colour codes.
finishLog() {
  # A downloaded fleetlab.sh that was never put in place (reset cancelled or failed).
  if [[ -n "$newFleetlab" ]]; then rm -f "$labDir/$newFleetlab"; fi
  # A progress line redraws itself with carriage returns. Keep only what was
  # left on screen, or one download fills the log with megabytes of spinner frames.
  sed -e $'s/\x1b\\[[0-9;?]*[A-Za-z]//g' -e $'s/\r*$//' -e $'s/.*\r//' "$rawLog" > "$logFile" || true
  rm -f "$rawLog"
  printf '    Log written to %s\n' "$logFile"
}
trap finishLog EXIT

volumeExists() {
  container volume ls 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$1"
}

containerExists() {
  container ls -a 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$1"
}

# downloadFleetlab <file name>
downloadFleetlab() {
  curl -fsSL "$scriptUrl" -o "$1"
  chmod +x "$1"
  detail "fleetlab.sh sha256: $(shasum -a 256 "$1" | awk '{print $1}')"
}

fleetctlVersion() {
  fleetctl --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
}

# Installs fleetctl through npm (the way the Fleet docs do it), pinned to the
# server's version when that is known. fleetctl has to be of the server's major
# line, so when the exact version is not on npm the newest one of that line is
# installed, never plain "latest". Returns non-zero instead of exiting, so a
# problem here cannot undo a lab that is already running.
installFleetctl() {
  local wantedVersion="$1"
  local wantedMajor="${wantedVersion%%.*}"
  local packageName="fleetctl"
  if ! command -v npm >/dev/null 2>&1; then
    if ! command -v brew >/dev/null 2>&1; then
      warn "npm and Homebrew are both missing. Install Node.js, then run: npm install -g fleetctl"
      return 1
    fi
    say "npm is missing. Installing Node.js with Homebrew"
    brew install node 2>&1 | tee -a "$rawLog" || return 1
  fi
  if [[ -n "$wantedVersion" ]]; then
    packageName="fleetctl@$wantedVersion"
  fi
  detail "run: npm install -g $packageName"
  if ! npm install -g "$packageName" 2>&1 | tee -a "$rawLog"; then
    [[ -n "$wantedVersion" ]] || return 1
    say "Version $wantedVersion is not on npm. Installing the newest fleetctl $wantedMajor"
    detail "run: npm install -g fleetctl@$wantedMajor"
    npm install -g "fleetctl@$wantedMajor" 2>&1 | tee -a "$rawLog" || return 1
  fi
}

# Installs Apple container when it is missing. fleetlab.sh setup can do this
# too, but it finds the installer through the GitHub API, which answers 403
# once an address has used up its 60 anonymous requests an hour. This reads the
# release page instead. If the installer cannot be found here either, the
# script goes on and fleetlab.sh setup has its try.
installAppleContainer() {
  local containerTag pkgUrl="" pkgName downloadDir answer=""
  containerTag="$(latestReleaseTag apple/container)"
  if [[ -n "$containerTag" ]]; then
    pkgUrl="$(releasePkgUrl apple/container "$containerTag" 'signed\.pkg$')"
  fi
  case "$pkgUrl" in
    https://github.com/apple/container/releases/download/*) ;;
    *) warn "Could not find the Apple container installer on its release page. fleetlab.sh setup tries next."
       return 0 ;;
  esac
  pkgName="$(basename "$pkgUrl")"
  detail "Installer: $pkgUrl"
  read -r -p "Download $pkgName and install it (asks for your admin password)? [y/N] " answer || true
  writeDisplayLog "    Install Apple container? Answer: ${answer:-none}"
  [[ "$answer" =~ ^[Yy]$ ]] || die "Install Apple container from https://github.com/apple/container/releases, then re-run."
  downloadDir="$(mktemp -d)"
  curl -fL --max-time 600 "$pkgUrl" -o "$downloadDir/$pkgName" \
    || die "Could not download $pkgUrl. Download it in the browser, install it, then re-run."
  detail "$pkgName sha256: $(shasum -a 256 "$downloadDir/$pkgName" | awk '{print $1}')"
  sudo installer -pkg "$downloadDir/$pkgName" -target / 2>&1 | tee -a "$rawLog" \
    || die "The Apple container installer did not finish. See the lines above. The package is in $downloadDir."
  rm -f "$downloadDir/$pkgName"
  rmdir "$downloadDir" 2>/dev/null || true
  hash -r
  if ! command -v container >/dev/null 2>&1 && [[ -x /usr/local/bin/container ]]; then
    PATH="$PATH:/usr/local/bin"
  fi
  command -v container >/dev/null 2>&1 || die "The installer ran, but 'container' is still not found. Open a new Terminal window and re-run."
  ok "Apple container installed: $(container --version 2>/dev/null | head -1)"
}

# ------------------------------------------------------------- preflight ---
say "Preflight"
[[ "$(uname -s)" == "Darwin" ]] || die "This script must run on macOS."
[[ "$(uname -m)" == "arm64" ]] || die "Apple silicon is required."
osVersion="$(sw_vers -productVersion)"
osMajor="${osVersion%%.*}"
(( osMajor >= 26 )) || die "macOS 26 or later is required (found $osVersion)."
ok "macOS $osVersion on $(uname -m), host $(hostname)"

# ----------------------------------------------------------------- detect ---
say "Looking for an existing deployment"
mkdir -p "$labDir"
cd "$labDir"
deployMode=clean
if command -v container >/dev/null 2>&1; then
  container ls >/dev/null 2>&1 || container system start
  # A failed listing must never be read as "no data", because that leads to a reset.
  container volume ls >/dev/null 2>&1 || die "Could not list container volumes, so an existing lab cannot be ruled out. Check: container volume ls"
  if volumeExists fleet-mysql; then
    if [[ "$resetLab" == "yes" ]]; then
      warn "Fleet data found and --reset given: the lab will be wiped."
    else
      deployMode=upgrade
      ok "Fleet data found (fleet-mysql volume). Upgrading in place; nothing is wiped."
      detail "To wipe it and deploy a clean lab instead, re-run with --reset"
    fi
  else
    detail "No Fleet data found. Deploying a clean lab."
  fi
else
  detail "Apple container is not installed yet. Deploying a clean lab."
fi

if [[ "$deployMode" == "upgrade" ]]; then
  # ---------------------------------------------------------------- upgrade ---
  [[ -f .env ]] || die "Fleet data exists but $labDir/.env is missing, and the data cannot be read without it. Restore .env (earlier copies are in $labDir/_backup-*), or re-run with --reset to wipe the lab."
  if [[ -f fleetlab.sh ]]; then
    detail "Keeping the existing fleetlab.sh, .env and certs"
  else
    say "fleetlab.sh is missing. Downloading it into $labDir"
    downloadFleetlab fleetlab.sh
  fi

  say "Making sure the lab is running"
  if containerExists fleet; then
    runRecorded ./fleetlab.sh start
  else
    runRecorded ./fleetlab.sh up
  fi

  say "Updating Fleet with 04-update-fleet.sh"
  updateOptions=()
  if [[ "$allowMajor" == "yes" ]]; then updateOptions+=(--major); fi
  "$projectDir/scripts/04-update-fleet.sh" ${updateOptions[@]+"${updateOptions[@]}"} || die "The update did not finish. The lab's data, .env and certs were left in place. See the newest 04-update log in $logDir"
else
  # ------------------------------------------------------ fetch fleetlab.sh --
  # The new fleetlab.sh waits next to the current one until the reset has gone
  # through. A cancelled reset then leaves the lab's own fleetlab.sh, and the
  # S3 patch that script 05 put into it, exactly as it was.
  say "Downloading fleetlab.sh into $labDir"
  newFleetlab="fleetlab.sh.new-$timeStamp"
  downloadFleetlab "$newFleetlab"

  # ---------------------------------------------------------------- reset ---
  say "Resetting the earlier deployment"
  if command -v container >/dev/null 2>&1; then
    # fleetlab.sh reset asks "Delete ALL Fleet data ... [y/N]". Answer y to continue.
    runRecorded "./$newFleetlab" reset
    if volumeExists fleet-mysql; then
      die "The fleet-mysql volume still exists, so the reset was cancelled or failed. Nothing was changed."
    fi
  else
    detail "Apple container is not installed yet, so there is nothing to reset."
  fi

  if [[ -f fleetlab.sh ]]; then
    mkdir -p "_backup-$timeStamp"
    mv fleetlab.sh "_backup-$timeStamp/fleetlab.sh"
  fi
  mv "$newFleetlab" fleetlab.sh
  newFleetlab=""

  if lsof -nP -iTCP:1337 -sTCP:LISTEN >/dev/null 2>&1; then
    lsof -nP -iTCP:1337 -sTCP:LISTEN | tee -a "$rawLog"
    die "Port 1337 is still in use by the process above. Stop it and re-run."
  fi

  # ----------------------------------------------------- park old config ---
  say "Parking the old .env and certs"
  if [[ -f .env || -d certs ]]; then
    mkdir -p "_backup-$timeStamp"
    [[ -f .env ]] && mv .env "_backup-$timeStamp/.env"
    [[ -d certs ]] && mv certs "_backup-$timeStamp/certs"
    ok "Moved to $labDir/_backup-$timeStamp (delete it yourself when no longer needed)"
  else
    detail "No earlier .env or certs found"
  fi

  # ------------------------------------------------------ Apple container ---
  if ! command -v container >/dev/null 2>&1; then
    say "Apple container is not installed"
    installAppleContainer
  fi

  # ---------------------------------------------------------------- setup ---
  say "fleetlab.sh setup (asks for your admin password)"
  runRecorded ./fleetlab.sh setup

  # ------------------------------------------------------------------- up ---
  say "fleetlab.sh up (first start takes 5-10 minutes under Rosetta)"
  runRecorded ./fleetlab.sh up
fi

# --------------------------------------------------------------- fleetctl ---
say "fleetctl"
serverVersion="$(container exec fleet /usr/bin/fleet version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
installedVersion="$(fleetctlVersion)"
if [[ -n "$installedVersion" && "$installedVersion" == "$serverVersion" ]]; then
  ok "fleetctl $installedVersion is installed and matches the server"
elif [[ -z "$serverVersion" && -n "$installedVersion" ]]; then
  # Without the server's version, "latest" could be the wrong major line.
  warn "The server's version could not be read. Keeping fleetctl $installedVersion; it has to be of the server's major line."
elif [[ -z "$serverVersion" ]]; then
  warn "The server's version could not be read, so fleetctl was not installed. Install the server's version by hand: npm install -g fleetctl@<version>"
else
  if [[ -n "$installedVersion" ]]; then
    detail "fleetctl $installedVersion is installed, the server runs ${serverVersion:-an unknown version}"
  else
    detail "fleetctl is not installed"
  fi
  if installFleetctl "$serverVersion"; then
    ok "fleetctl now: $(fleetctlVersion)"
  else
    warn "fleetctl was not installed. The lab is up; install it by hand: npm install -g fleetctl@$serverVersion"
  fi
fi

# ------------------------------------------------------------ state file ---
say "Writing $stateFile"
lanIp="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo unknown)"
fleetPort="$(grep -E '^FLEET_SERVER_PORT=' .env | cut -d= -f2 || true)"
fleetPort="${fleetPort:-1337}"
{
  echo "generated:        $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "host:             $(hostname)"
  echo "macOS:            $osVersion"
  echo "container:        $(container --version 2>/dev/null | head -1)"
  echo "labDir:           $labDir"
  echo "lanIp:            $lanIp"
  echo "localUrl:         https://localhost:$fleetPort"
  echo "lanUrl:           https://$lanIp:$fleetPort"
  echo "fleetVersion:     $(container exec fleet /usr/bin/fleet version 2>/dev/null | head -1)"
  echo "fleetctl:         $(fleetctlVersion)"
  echo "fleetImage:       $(grep -E '^FLEET_IMAGE=' .env | cut -d= -f2 || true)"
  echo "licenseKeySet:    $(grep -qE '^FLEET_LICENSE_KEY=.+' .env && echo yes || echo no)"
  echo "certSans:         $(openssl x509 -in certs/fleet.crt -noout -text | grep -A1 'Subject Alternative Name' | tail -1 | sed 's/^ *//')"
  echo "certExpires:      $(openssl x509 -in certs/fleet.crt -noout -enddate | cut -d= -f2)"
  echo "healthz:          $(curl -s --cacert certs/fleet.crt --max-time 5 -o /dev/null -w '%{http_code}' "https://localhost:$fleetPort/healthz")"
  echo
  echo "containers:"
  container ls -a | awk 'NR==1 || /fleet/'
  echo
  echo "volumes:"
  container volume ls | awk 'NR==1 || /fleet/'
} > "$stateFile" 2>&1

say "Done. Fleet answers at https://localhost:$fleetPort"
if [[ "$deployMode" == "clean" ]]; then
  say "Next: $projectDir/scripts/02-cloudflare-tunnel.sh"
  detail "Once the public URL is live: fleetctl config set --address https://<public hostname> && fleetctl login"
fi

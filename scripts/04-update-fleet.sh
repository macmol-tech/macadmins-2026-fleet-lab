#!/usr/bin/env bash
# 04-update-fleet.sh
#
# Updates the Fleet server in the lab when a newer release exists.
#
# What it does, in order:
#   1. Reads the running Fleet version and the latest release on GitHub
#   2. Stops if there is nothing to update (unless --force). It never goes down a version.
#   3. Dumps the Fleet database to ~/fleet-lab/backups/ (kept out of the project folder)
#   4. If FLEET_IMAGE is pinned in .env, moves the pin to the new version (.env is backed up)
#   5. Runs "fleetlab.sh update" (pulls the image, recreates the container, runs migrations)
#   6. Waits for Fleet, checks the local and public URL, records the result
#
# A new major release (Fleet 4 to Fleet 5) is handled apart, because it breaks
# the API, the GitOps YAML and fleetctl, and because the image tag "latest"
# moves to it on its own. Following https://fleetdm.com/guides/upgrade-to-fleet-5:
#   - Without --major the script stays on the running major line. It updates to
#     the newest release of that line and pins FLEET_IMAGE there, so that nothing
#     else ("fleetlab.sh update", script 05) pulls the new major by accident.
#   - With --major it first brings the lab to the newest release of the running
#     major line, then to the latest release. Each step gets its own database dump.
#
# Usage:
#   scripts/04-update-fleet.sh            update within the running major line
#   scripts/04-update-fleet.sh --check    only report versions, change nothing
#   scripts/04-update-fleet.sh --force    recreate the container even if there is nothing to update
#   scripts/04-update-fleet.sh --pin      also pin FLEET_IMAGE to the new version
#   scripts/04-update-fleet.sh --major    also cross to a new major release (asks first)
#
# Going back: database migrations are one-way, and an older major cannot read
# the settings a newer one renames. To return to the old version, set
# FLEET_IMAGE in ~/fleet-lab/.env to the old tag, restore the dump into
# fleet-mysql, then run ./fleetlab.sh update.

set -euo pipefail

labDir="${FLEET_LAB_DIR:-$HOME/fleet-lab}"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
logDir="$projectDir/logs"
backupDir="$labDir/backups"
timeStamp="$(date +%Y%m%d-%H%M%S)"
logFile="$logDir/04-update-$timeStamp.log"
historyFile="$logDir/update-history.txt"
releaseApi="https://api.github.com/repos/fleetdm/fleet/releases/latest"
checkOnly=no
forceUpdate=no
pinImage=no
allowMajor=no

for arg in "$@"; do
  case "$arg" in
    --check) checkOnly=yes ;;
    --force) forceUpdate=yes ;;
    --pin)   pinImage=yes ;;
    --major) allowMajor=yes ;;
    *) echo "Unknown option: $arg (use --check, --force, --pin or --major)"; exit 2 ;;
  esac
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

envValue() {
  grep -E "^$1=" "$labDir/.env" | head -1 | cut -d= -f2- || true
}

runningVersion() {
  container exec fleet /usr/bin/fleet version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
}

httpCode() {
  curl -s --max-time 10 -o /dev/null -w '%{http_code}' "$@" || true
}

containerRunning() {
  container ls 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$1"
}

# setFleetImage <image>: write FLEET_IMAGE to .env. The first change of a run
# saves the previous .env next to it.
envBackedUp=no
setFleetImage() {
  if [[ "$(envValue FLEET_IMAGE)" == "$1" ]]; then
    detail "FLEET_IMAGE is already $1"
    return 0
  fi
  if [[ "$envBackedUp" == "no" ]]; then
    cp "$labDir/.env" "$labDir/.env.bak-$timeStamp"
    chmod 600 "$labDir/.env.bak-$timeStamp"
    envBackedUp=yes
  fi
  if grep -qE '^FLEET_IMAGE=' "$labDir/.env"; then
    sed -i '' "s|^FLEET_IMAGE=.*|FLEET_IMAGE=$1|" "$labDir/.env"
  else
    printf 'FLEET_IMAGE=%s\n' "$1" >> "$labDir/.env"
  fi
  ok "FLEET_IMAGE set to $1 (previous .env saved as .env.bak-$timeStamp)"
}

# runUpdateStep <target version> <image>: one database dump, one
# "fleetlab.sh update", one check. An empty image leaves .env as it is; an
# empty target version means "whatever the image setting points at".
# Stops the script when Fleet does not come back healthy or lands on another
# version than a pinned image names.
backupFile=""
runUpdateStep() {
  local stepVersion="$1" stepImage="$2"
  local versionBefore versionAfter localCode publicCode updateCommand updateResult verifyTries

  versionBefore="$(runningVersion)"
  if [[ -n "$stepVersion" && "$stepVersion" == "$versionBefore" ]]; then
    say "Recreating the Fleet container on $stepVersion"
  else
    say "Updating from ${versionBefore:-unknown} to ${stepVersion:-the image setting}"
  fi

  say "Database backup"
  mkdir -p "$backupDir"
  chmod 700 "$backupDir"
  backupFile="$backupDir/fleet-${versionBefore:-unknown}-$(date +%Y%m%d-%H%M%S).sql.gz"
  container exec fleet-mysql mysqldump -h 127.0.0.1 -u"$mysqlUser" -p"$mysqlPassword" \
    --single-transaction --no-tablespaces "$mysqlDatabase" 2>/dev/null | gzip > "$backupFile"
  chmod 600 "$backupFile"
  if ! gunzip -c "$backupFile" | tail -1 | grep -q 'Dump completed'; then
    die "The database dump is incomplete ($backupFile). Fleet was not touched."
  fi
  ok "Backup written: $backupFile ($(du -h "$backupFile" | awk '{print $1}'))"

  say "Image setting"
  if [[ -n "$stepImage" ]]; then
    setFleetImage "$stepImage"
  else
    detail "Image follows '$imageTag'; .env left unchanged"
  fi

  say "fleetlab.sh update"
  # A failed update must still reach the checks below, so that it lands in the
  # history file and the message says where the backup is.
  updateCommand=ok
  (cd "$labDir" && ./fleetlab.sh update) 2>&1 | sed -e $'s/\x1b\\[[0-9;?]*[A-Za-z]//g' -e $'s/\r//g' | tee -a "$logFile" || updateCommand=failed

  say "Verify"
  localCode=""
  verifyTries=90
  # fleetlab.sh has already waited for Fleet before it gave up, so look only once.
  [[ "$updateCommand" == "ok" ]] || verifyTries=1
  for _ in $(seq 1 "$verifyTries"); do
    localCode="$(httpCode --cacert "$labDir/certs/fleet.crt" "https://localhost:$fleetPort/healthz")"
    [[ "$localCode" == "200" ]] && break
    sleep 5
  done
  versionAfter="$(runningVersion)"
  # Before 02-cloudflare-tunnel.sh has run there is no public URL to check.
  publicCode="none"
  if [[ -n "$publicHostname" ]]; then
    publicCode="$(httpCode "https://$publicHostname/healthz")"
  fi
  detail "Version now:    ${versionAfter:-unknown}"
  detail "Local healthz:  $localCode"
  detail "Public healthz: $publicCode"

  updateResult=ok
  [[ "$updateCommand" == "ok" && "$localCode" == "200" ]] || updateResult=failed
  printf '%s  %s -> %s  local=%s public=%s  %s  backup=%s\n' "$(date '+%Y-%m-%d %H:%M')" \
    "${versionBefore:-unknown}" "${versionAfter:-unknown}" "$localCode" "$publicCode" "$updateResult" "$backupFile" >> "$historyFile"

  if [[ "$updateCommand" != "ok" && "$localCode" == "200" ]]; then
    die "fleetlab.sh update stopped with an error (see the lines above). Fleet still answers, on ${versionAfter:-an unknown version}. The backup is at $backupFile"
  fi
  if [[ "$updateResult" != "ok" ]]; then
    die "Fleet did not come back healthy. Check: cd $labDir && ./fleetlab.sh logs. The backup is at $backupFile"
  fi
  if [[ -n "$stepVersion" && "$versionAfter" != "$stepVersion" ]]; then
    if [[ -n "$stepImage" && "${stepImage##*:}" != "latest" ]]; then
      die "Fleet runs ${versionAfter:-an unknown version}, but $stepImage was asked for. Nothing further was done. The backup is at $backupFile"
    fi
    say "Note: Fleet runs $versionAfter, not $stepVersion. The 'latest' image may not have been published yet; try again later or use --pin."
  fi
  if [[ -n "$publicHostname" && "$publicCode" != "200" ]]; then
    say "Note: the public URL answered $publicCode. Run 03-verify.sh to see which part is down."
  fi
}

# --------------------------------------------------------------- versions ---
say "Versions"
[[ -f "$labDir/.env" ]] || die "$labDir/.env not found. Deploy the lab first with 01-deploy-fleet-lab.sh."
for containerName in fleet fleet-mysql; do
  containerRunning "$containerName" || die "Container $containerName is not running. Start the lab first: cd $labDir && ./fleetlab.sh start"
done

fleetPort="$(envValue FLEET_SERVER_PORT)"
fleetPort="${fleetPort:-1337}"
fleetImage="$(envValue FLEET_IMAGE)"
fleetImage="${fleetImage:-fleetdm/fleet:latest}"
imageTag="${fleetImage##*:}"
mysqlUser="$(envValue MYSQL_USER)"
mysqlPassword="$(envValue MYSQL_PASSWORD)"
mysqlDatabase="$(envValue MYSQL_DATABASE)"
currentVersion="$(runningVersion)"
latestVersion="$(curl -fsSL --max-time 15 "$releaseApi" 2>/dev/null \
  | grep -oE '"tag_name": *"[^"]*"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
# The GitHub API answers 403 once an address has used up its anonymous requests.
# The release page says the same thing without that limit.
if [[ -z "$latestVersion" ]]; then
  latestVersion="$(latestReleaseTag fleetdm/fleet | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
fi

currentMajor="$(versionMajor "$currentVersion")"
latestMajor="$(versionMajor "$latestVersion")"
# A new major line is out when the latest release is one or more majors ahead.
# The newest release of the running line is where a lab stops on the way.
majorAhead=no
bridgeVersion=""
if [[ -n "$currentMajor" && -n "$latestMajor" ]] && (( latestMajor > currentMajor )); then
  majorAhead=yes
  bridgeVersion="$(newestFleetInMajor "$currentMajor")"
fi

detail "Running version: ${currentVersion:-unknown}"
detail "Latest release:  ${latestVersion:-lookup failed}"
detail "Image setting:   $fleetImage"
if [[ "$majorAhead" == "yes" ]]; then
  detail "Newest Fleet $currentMajor:  ${bridgeVersion:-lookup failed}"
fi

if [[ "$checkOnly" == "yes" ]]; then
  if [[ -z "$latestVersion" ]]; then
    warn "Could not read the latest release from GitHub, so this check cannot say whether an update exists."
  elif [[ "$currentVersion" == "$latestVersion" ]]; then
    ok "Fleet is up to date."
  elif versionIsNewer "$currentVersion" "$latestVersion"; then
    ok "Fleet runs $currentVersion, which is newer than the release GitHub marks as latest ($latestVersion). Nothing to do."
  elif [[ "$majorAhead" == "yes" ]]; then
    if [[ -n "$bridgeVersion" ]] && versionIsNewer "$bridgeVersion" "$currentVersion"; then
      say "An update within Fleet $currentMajor is available: $currentVersion -> $bridgeVersion"
    fi
    say "A new major release is available: Fleet $latestVersion. It has breaking changes."
    detail "Read $fleetUpgradeGuide first, then run: $0 --major"
    if [[ "$imageTag" == "latest" ]]; then
      detail "FLEET_IMAGE follows 'latest', so a plain './fleetlab.sh update' would pull Fleet $latestMajor. Running this script without --check pins it to Fleet $currentMajor."
    fi
  else
    say "An update is available: ${currentVersion:-unknown} -> $latestVersion"
  fi
  exit 0
fi

# ----------------------------------------------------------------- decide ---
# The plan is a list of steps, each "target version|image". An empty image
# leaves .env alone.
say "Decide"
updateSteps=()
keepPin="no"
if [[ "$pinImage" == "yes" || "$imageTag" != "latest" ]]; then keepPin="yes"; fi
crossedMajor=no

if [[ -z "$latestVersion" ]]; then
  [[ "$forceUpdate" == "yes" ]] \
    || die "Could not read the latest release from GitHub. Re-run later, or use --force to recreate the container on the current image setting."
  if [[ "$imageTag" == "latest" && -n "$currentVersion" ]]; then
    # "latest" may have moved to a new major since this lab last pulled it.
    warn "The release lookup failed and FLEET_IMAGE follows 'latest'. Recreating on the running version so that no new major release is pulled unseen."
    updateSteps+=("$currentVersion|fleetdm/fleet:v$currentVersion")
  else
    updateSteps+=("|")
  fi
elif [[ -z "$currentVersion" ]]; then
  warn "The running Fleet version could not be read, so a major step cannot be ruled out."
  [[ "$forceUpdate" == "yes" ]] || die "Check the lab with 03-verify.sh first, or use --force to update to $latestVersion anyway."
  if [[ "$keepPin" == "yes" ]]; then updateSteps+=("$latestVersion|fleetdm/fleet:v$latestVersion"); else updateSteps+=("$latestVersion|"); fi
elif [[ "$currentVersion" == "$latestVersion" ]]; then
  if [[ "$forceUpdate" != "yes" ]]; then
    ok "Fleet is already on $currentVersion. Nothing to do."
    exit 0
  fi
  updateSteps+=("$currentVersion|")
elif versionIsNewer "$currentVersion" "$latestVersion"; then
  # GitHub can mark a patch of an older line as "latest". Going there would be a downgrade.
  if [[ "$forceUpdate" != "yes" ]]; then
    ok "Fleet runs $currentVersion, which is newer than the release GitHub marks as latest ($latestVersion). Nothing to do."
    exit 0
  fi
  updateSteps+=("$currentVersion|fleetdm/fleet:v$currentVersion")
elif [[ "$majorAhead" != "yes" ]]; then
  if [[ "$keepPin" == "yes" ]]; then updateSteps+=("$latestVersion|fleetdm/fleet:v$latestVersion"); else updateSteps+=("$latestVersion|"); fi
else
  [[ -n "$bridgeVersion" ]] \
    || die "Fleet $latestVersion is a new major release, and the newest Fleet $currentMajor release could not be looked up. Fleet's guide asks for that one first, so nothing was changed. Re-run later."
  if versionIsNewer "$bridgeVersion" "$currentVersion"; then
    updateSteps+=("$bridgeVersion|fleetdm/fleet:v$bridgeVersion")
  fi
  if [[ "$allowMajor" == "yes" ]]; then
    crossedMajor=yes
    if [[ "$keepPin" == "yes" ]]; then
      updateSteps+=("$latestVersion|fleetdm/fleet:v$latestVersion")
    else
      # Back to the setting the lab had before the stop on the way.
      updateSteps+=("$latestVersion|$fleetImage")
    fi
  else
    say "Fleet $latestVersion is a new major release with breaking changes. This run stays on Fleet $currentMajor."
    detail "Read $fleetUpgradeGuide, then run: $0 --major"
    if (( ${#updateSteps[@]} == 0 )); then
      if [[ "$forceUpdate" == "yes" ]]; then
        updateSteps+=("$currentVersion|fleetdm/fleet:v$currentVersion")
      else
        # Nothing to update, but "latest" would still pull the new major.
        if [[ "$imageTag" == "latest" ]]; then
          setFleetImage "fleetdm/fleet:v$currentVersion"
          detail "That keeps './fleetlab.sh update' and script 05 on Fleet $currentMajor."
        fi
        ok "Fleet is on $currentVersion, the newest Fleet $currentMajor release. Nothing to do."
        exit 0
      fi
    fi
  fi
fi

if [[ "$crossedMajor" == "yes" ]]; then
  warn "Fleet $latestMajor is a major release. It renames parts of the REST API, the GitOps YAML and fleetctl, and fleetctl $currentMajor stops working against it."
  detail "Before you go on, read $fleetUpgradeGuide and check:"
  detail "  - the GitOps repository: its YAML keys, and fleetctl $latestMajor in its workflow"
  detail "  - scripts and tools that call the Fleet API, FleetImporter among them (script 06 checks it)"
  detail "The script dumps the database before each step. Fleet $currentMajor cannot read what Fleet $latestMajor renames, so going back means restoring that dump."
  answer=""
  read -r -p "Upgrade this lab to Fleet $latestVersion now? [y/N] " answer || true
  writeDisplayLog "    Upgrade to Fleet $latestVersion? Answer: ${answer:-none}"
  [[ "$answer" =~ ^[Yy]$ ]] || die "Cancelled. Nothing was changed."
fi

# ----------------------------------------------------------------- update ---
for updateStep in "${updateSteps[@]}"; do
  runUpdateStep "${updateStep%%|*}" "${updateStep#*|}"
done

newVersion="$(runningVersion)"
if [[ "$crossedMajor" == "yes" ]]; then
  say "Fleet $latestMajor: what to do next"
  detail "fleetctl has to match the server. Run 01-deploy-fleet-lab.sh, or: npm install -g fleetctl@${newVersion:-$latestVersion}"
  detail "Run 06-autopkg-fleet.sh again. It checks FleetImporter and the GitOps repository against Fleet $latestMajor."
  detail "The step-by-step list of renamed endpoints and keys: $fleetUpgradeGuide"
fi
say "Done. History: $historyFile"

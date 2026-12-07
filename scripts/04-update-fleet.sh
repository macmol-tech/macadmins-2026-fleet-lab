#!/usr/bin/env bash
# 04-update-fleet.sh
#
# Updates the Fleet server in the lab when a newer release exists.
#
# What it does, in order:
#   1. Reads the running Fleet version and the latest release on GitHub
#   2. Stops if there is nothing to update (unless --force)
#   3. Dumps the Fleet database to ~/fleet-lab/backups/ (kept out of the project folder)
#   4. If FLEET_IMAGE is pinned in .env, moves the pin to the new version (.env is backed up)
#   5. Runs "fleetlab.sh update" (pulls the image, recreates the container, runs migrations)
#   6. Waits for Fleet, checks the local and public URL, records the result
#
# Usage:
#   scripts/04-update-fleet.sh            update if a newer release exists
#   scripts/04-update-fleet.sh --check    only report versions, change nothing
#   scripts/04-update-fleet.sh --force    update even if versions match or the lookup fails
#   scripts/04-update-fleet.sh --pin      also pin FLEET_IMAGE to the new version
#
# Going back: database migrations are one-way. To return to the old version, set
# FLEET_IMAGE in ~/fleet-lab/.env to the old tag, restore the dump into fleet-mysql,
# then run ./fleetlab.sh update.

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

for arg in "$@"; do
  case "$arg" in
    --check) checkOnly=yes ;;
    --force) forceUpdate=yes ;;
    --pin)   pinImage=yes ;;
    *) echo "Unknown option: $arg (use --check, --force or --pin)"; exit 2 ;;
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
currentVersion="$(runningVersion)"
latestVersion="$(curl -fsSL --max-time 15 "$releaseApi" 2>/dev/null \
  | grep -oE '"tag_name": *"[^"]*"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
# The GitHub API answers 403 once an address has used up its anonymous requests.
# The release page says the same thing without that limit.
if [[ -z "$latestVersion" ]]; then
  latestVersion="$(latestReleaseTag fleetdm/fleet | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
fi

detail "Running version: ${currentVersion:-unknown}"
detail "Latest release:  ${latestVersion:-lookup failed}"
detail "Image setting:   $fleetImage"

if [[ "$checkOnly" == "yes" ]]; then
  if [[ -n "$latestVersion" && "$currentVersion" == "$latestVersion" ]]; then
    ok "Fleet is up to date."
  elif [[ -n "$latestVersion" ]]; then
    say "An update is available: $currentVersion -> $latestVersion"
  else
    warn "Could not read the latest release from GitHub, so this check cannot say whether an update exists."
  fi
  exit 0
fi

# ----------------------------------------------------------------- decide ---
say "Decide"
if [[ -z "$latestVersion" && "$forceUpdate" != "yes" ]]; then
  die "Could not read the latest release from GitHub. Re-run later, or use --force to pull whatever the image setting points at."
fi
if [[ "$currentVersion" == "$latestVersion" && "$forceUpdate" != "yes" ]]; then
  ok "Fleet is already on $currentVersion. Nothing to do."
  exit 0
fi
say "Updating from ${currentVersion:-unknown} to ${latestVersion:-the image setting}"

# ----------------------------------------------------------------- backup ---
say "Database backup"
mysqlUser="$(envValue MYSQL_USER)"
mysqlPassword="$(envValue MYSQL_PASSWORD)"
mysqlDatabase="$(envValue MYSQL_DATABASE)"
mkdir -p "$backupDir"
chmod 700 "$backupDir"
backupFile="$backupDir/fleet-${currentVersion:-unknown}-$timeStamp.sql.gz"
container exec fleet-mysql mysqldump -h 127.0.0.1 -u"$mysqlUser" -p"$mysqlPassword" \
  --single-transaction --no-tablespaces "$mysqlDatabase" 2>/dev/null | gzip > "$backupFile"
chmod 600 "$backupFile"
if ! gunzip -c "$backupFile" | tail -1 | grep -q 'Dump completed'; then
  die "The database dump is incomplete ($backupFile). Fleet was not touched."
fi
ok "Backup written: $backupFile ($(du -h "$backupFile" | awk '{print $1}'))"

# -------------------------------------------------------------------- pin ---
say "Image setting"
imageTag="${fleetImage##*:}"
if [[ -n "$latestVersion" && ( "$pinImage" == "yes" || "$imageTag" != "latest" ) ]]; then
  newImage="fleetdm/fleet:v$latestVersion"
  cp "$labDir/.env" "$labDir/.env.bak-$timeStamp"
  chmod 600 "$labDir/.env.bak-$timeStamp"
  if grep -qE '^FLEET_IMAGE=' "$labDir/.env"; then
    sed -i '' "s|^FLEET_IMAGE=.*|FLEET_IMAGE=$newImage|" "$labDir/.env"
  else
    printf 'FLEET_IMAGE=%s\n' "$newImage" >> "$labDir/.env"
  fi
  ok "FLEET_IMAGE set to $newImage (previous .env saved as .env.bak-$timeStamp)"
else
  detail "Image follows '$imageTag'; .env left unchanged"
fi

# ----------------------------------------------------------------- update ---
say "fleetlab.sh update"
cd "$labDir"
# A failed update must still reach the checks below, so that it lands in the
# history file and the message says where the backup is.
updateCommand=ok
./fleetlab.sh update 2>&1 | sed -e $'s/\x1b\\[[0-9;?]*[A-Za-z]//g' -e $'s/\r//g' | tee -a "$logFile" || updateCommand=failed

# ----------------------------------------------------------------- verify ---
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
newVersion="$(runningVersion)"
# Before 02-cloudflare-tunnel.sh has run there is no public URL to check.
publicCode="none"
if [[ -n "$publicHostname" ]]; then
  publicCode="$(httpCode "https://$publicHostname/healthz")"
fi
detail "Version now:    ${newVersion:-unknown}"
detail "Local healthz:  $localCode"
detail "Public healthz: $publicCode"

updateResult=ok
[[ "$updateCommand" == "ok" && "$localCode" == "200" ]] || updateResult=failed
printf '%s  %s -> %s  local=%s public=%s  %s  backup=%s\n' "$(date '+%Y-%m-%d %H:%M')" \
  "${currentVersion:-unknown}" "${newVersion:-unknown}" "$localCode" "$publicCode" "$updateResult" "$backupFile" >> "$historyFile"

if [[ "$updateCommand" != "ok" && "$localCode" == "200" ]]; then
  die "fleetlab.sh update stopped with an error (see the lines above). Fleet still answers, on ${newVersion:-an unknown version}. The backup is at $backupFile"
fi
if [[ "$updateResult" != "ok" ]]; then
  die "Fleet did not come back healthy. Check: cd $labDir && ./fleetlab.sh logs. The backup is at $backupFile"
fi
if [[ -n "$latestVersion" && "$newVersion" != "$latestVersion" ]]; then
  say "Note: Fleet runs $newVersion, not $latestVersion. The '$imageTag' image may not have been published yet; try again later or use --pin."
fi
if [[ -n "$publicHostname" && "$publicCode" != "200" ]]; then
  say "Note: the public URL answered $publicCode. Run 03-verify.sh to see which part is down."
fi
say "Done. History: $historyFile"

#!/usr/bin/env bash
# 03-verify.sh
#
# Read-only health report for the Fleet lab and its Cloudflare Tunnel.
# Writes <project>/logs/verify-latest.txt (no secrets) so the result can be
# reviewed and pasted into the runbook evidence log.
#
# Run it from Terminal:  scripts/03-verify.sh

set -uo pipefail

labDir="${FLEET_LAB_DIR:-$HOME/fleet-lab}"
originPort="${FLEET_PORT:-1337}"
caFile="$labDir/certs/fleet.crt"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
reportFile="$projectDir/logs/verify-latest.txt"
passCount=0
failCount=0

mkdir -p "$projectDir/logs"
: > "$reportFile"

# shellcheck source=lib/display.sh
source "$projectDir/scripts/lib/display.sh"
displayLog="$reportFile"
displayLogStamp="no"
# shellcheck source=lib/settings.sh
source "$projectDir/scripts/lib/settings.sh"
loadLabSettings

checkResult() {
  # checkResult <label> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    ok "$1 ($3)"
    passCount=$((passCount + 1))
  else
    problem "$1 (expected $2, got '$3')"
    failCount=$((failCount + 1))
  fi
}

# Show a command's output as detail lines, on screen and in the report.
detailLines() {
  local outputLine
  while IFS= read -r outputLine; do detail "$outputLine"; done
}

httpCode() {
  curl -s --max-time 10 -o /dev/null -w '%{http_code}' "$@" || true
}

say "Fleet lab verification - $(date '+%Y-%m-%d %H:%M:%S %Z')"
detail "host: $(hostname)   macOS: $(sw_vers -productVersion)"

say "Containers"
container ls -a 2>&1 | awk 'NR==1 || /fleet/' | detailLines
for containerName in fleet fleet-mysql fleet-redis; do
  if container ls 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$containerName"; then
    checkResult "container $containerName running" yes yes
  else
    checkResult "container $containerName running" yes no
  fi
done

say "Origin (this Mac)"
checkResult "local healthz with certificate verification" 200 "$(httpCode --cacert "$caFile" "https://localhost:$originPort/healthz")"
detail "fleet version: $(container exec fleet /usr/bin/fleet version 2>/dev/null | head -1)"
detail "cert SANs:     $(openssl x509 -in "$caFile" -noout -text 2>/dev/null | grep -A1 'Subject Alternative Name' | tail -1 | sed 's/^ *//')"
detail "cert expires:  $(openssl x509 -in "$caFile" -noout -enddate 2>/dev/null | cut -d= -f2)"

if [[ -z "$publicHostname" ]]; then
  say "Cloudflare Tunnel and public URL"
  problem "This lab has no public hostname yet. Run 02-cloudflare-tunnel.sh first."
  failCount=$((failCount + 1))
  say "Summary: $passCount passed, $failCount failed"
  detail "Report: $reportFile"
  exit 1
fi

say "Cloudflare Tunnel"
detail "$(cloudflared --version 2>&1)"
cloudflared tunnel info "$tunnelName" 2>&1 | detailLines
# The list goes into a variable first. With pipefail, "launchctl list | grep -q"
# can report no match when grep finds the label and exits before launchctl has
# finished writing.
loadedAgents="$(launchctl list 2>/dev/null || true)"
if grep -q 'tech.macmol.fleetlab.tunnel' <<< "$loadedAgents"; then
  checkResult "tunnel launch agent loaded" yes yes
else
  checkResult "tunnel launch agent loaded" yes no
fi
detail "DNS: $(dig +short CNAME "$publicHostname" 2>/dev/null | head -1) / $(dig +short "$publicHostname" 2>/dev/null | tr '\n' ' ')"

say "Public URL"
checkResult "public healthz" 200 "$(httpCode "https://$publicHostname/healthz")"
# API clients are not browsers. Cloudflare's Browser Integrity Check answers them
# with 403 (error 1010), which breaks FleetImporter and can break agents later.
pythonClientCode="$(httpCode -A 'Python-urllib/3.10' "https://$publicHostname/healthz")"
checkResult "public healthz as a Python client" 200 "$pythonClientCode"
if [[ "$pythonClientCode" == "403" ]]; then
  detail "Cloudflare blocks non-browser clients. Turn off Browser Integrity Check for $publicHostname (Security > Settings, configuration rule)."
fi
publicHeaders="$(curl -sI --max-time 10 "https://$publicHostname/healthz" 2>/dev/null | tr -d '\r')"
if grep -qi '^server: cloudflare' <<< "$publicHeaders"; then
  checkResult "served through Cloudflare" yes yes
else
  checkResult "served through Cloudflare" yes no
fi
detail "cf-ray: $(grep -i '^cf-ray:' <<< "$publicHeaders" | cut -d' ' -f2)"

say "Summary: $passCount passed, $failCount failed"
detail "Report: $reportFile"
[[ "$failCount" -eq 0 ]]

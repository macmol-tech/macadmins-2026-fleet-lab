#!/usr/bin/env bash
# 02-cloudflare-tunnel.sh
#
# Publishes the Fleet lab on a public hostname of yours through a locally-managed
# Cloudflare Tunnel, following https://developers.cloudflare.com/tunnel/
#
# The hostname is yours to choose, for example fleet.example.com. The first run
# asks for it and writes it to logs/tunnel-state.txt, where the other scripts
# read it. Later runs do not ask again.
#
# What it does, in order:
#   1. Checks that Fleet answers locally and that its certificate verifies
#   2. Installs cloudflared with Homebrew if it is missing
#   3. Runs "cloudflared tunnel login" (opens your browser; pick the zone of your hostname)
#   4. Creates the named tunnel (or reuses it). If a tunnel called "fleet-lab"
#      already exists in your account and belongs to another Mac, it is left
#      alone and this Mac gets a tunnel with the Mac's name added
#   5. Writes ~/.cloudflared/config.yml (an existing one is backed up first)
#   6. Validates the ingress rules
#   7. Creates the DNS CNAME for the public hostname. If a record with that name
#      already exists (a deleted tunnel leaves its record behind), it asks before
#      replacing it
#   8. Installs a launch agent that runs the tunnel (starts at login, no sudo)
#   9. Waits for the public URL to answer
#
# Safe to re-run. Run it from Terminal:
#   scripts/02-cloudflare-tunnel.sh
#   scripts/02-cloudflare-tunnel.sh --hostname NAME   use this public hostname and remember it
#   scripts/02-cloudflare-tunnel.sh --overwrite-dns   replace an existing DNS record without asking

set -euo pipefail

labDir="${FLEET_LAB_DIR:-$HOME/fleet-lab}"
originPort="${FLEET_PORT:-1337}"
originUrl="https://localhost:$originPort"
caFile="$labDir/certs/fleet.crt"
cfDir="$HOME/.cloudflared"
configFile="$cfDir/config.yml"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
logDir="$projectDir/logs"
timeStamp="$(date +%Y%m%d-%H%M%S)"
logFile="$logDir/02-tunnel-$timeStamp.log"
overwriteDns=no
hostnameOption=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --overwrite-dns) overwriteDns=yes ;;
    --hostname)      shift; hostnameOption="${1:?--hostname needs a value, for example fleet.example.com}" ;;
    *) echo "Unknown option: $1 (use --hostname NAME or --overwrite-dns)"; exit 2 ;;
  esac
  shift
done

mkdir -p "$logDir" "$projectDir/cloudflared"

# shellcheck source=lib/display.sh
source "$projectDir/scripts/lib/display.sh"
displayLog="$logFile"
# shellcheck source=lib/settings.sh
source "$projectDir/scripts/lib/settings.sh"
loadLabSettings

httpCode() {
  curl -s --max-time 10 -o /dev/null -w '%{http_code}' "$@" || true
}

# tunnelIdFor <tunnel name>: the ID of that tunnel in your account, empty if there is none.
tunnelIdFor() {
  cloudflared tunnel list --name "$1" --output json 2>/dev/null \
    | grep -o '"id": *"[^"]*"' | head -1 | cut -d'"' -f4 || true
}

# -------------------------------------------------------- public hostname ---
say "Public hostname"
if [[ -n "$hostnameOption" ]]; then
  publicHostname="$hostnameOption"
  hostnameSource="--hostname"
fi
if [[ -z "$publicHostname" ]]; then
  detail "This lab has no public hostname yet. Choose a name under a domain whose DNS"
  detail "is at Cloudflare, for example fleet.example.com. It is asked for only once."
  if [[ -t 0 ]]; then
    read -r -p "Public hostname: " publicHostname || true
    writeDisplayLog "    Public hostname? Answer: ${publicHostname:-none}"
  fi
  [[ -n "$publicHostname" ]] || die "No public hostname given. Re-run with: $0 --hostname fleet.example.com"
  hostnameSource="your answer"
fi
publicHostname="$(printf '%s' "$publicHostname" | tr '[:upper:]' '[:lower:]' | sed -E -e 's#^https?://##' -e 's#/.*$##')"
hostnamePattern='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?){2,}$'
[[ "$publicHostname" =~ $hostnamePattern ]] \
  || die "'$publicHostname' cannot be the lab's hostname. Use a name under your domain, such as fleet.example.com."
ok "$publicHostname (from $hostnameSource)"

# ---------------------------------------------------------- origin check ---
say "Checking the Fleet origin at $originUrl"
[[ -f "$caFile" ]] || die "$caFile not found. Run 01-deploy-fleet-lab.sh first."
originCode="$(httpCode --cacert "$caFile" "$originUrl/healthz")"
[[ "$originCode" == "200" ]] || die "Fleet did not answer 200 on $originUrl/healthz with certificate verification (got '$originCode'). Check: cd $labDir && ./fleetlab.sh status"
ok "Origin healthy and its certificate verifies against $caFile"

# The zone must be hosted on Cloudflare DNS, otherwise the tunnel hostname cannot resolve.
# The zone is the closest parent of the hostname that has nameservers of its own.
zoneName="${publicHostname#*.}"
nameServers=""
zoneCandidate="$zoneName"
while [[ "$zoneCandidate" == *.* ]]; do
  nameServers="$(dig +short NS "$zoneCandidate" 2>/dev/null | tr '\n' ' ' || true)"
  if [[ -n "$nameServers" ]]; then
    zoneName="$zoneCandidate"
    break
  fi
  zoneCandidate="${zoneCandidate#*.}"
done
detail "Nameservers for $zoneName: ${nameServers:-none found}"
if ! grep -qi 'cloudflare\.com' <<< "$nameServers"; then
  die "$zoneName is not served by Cloudflare nameservers. Add the zone to Cloudflare and switch its nameservers first, or re-run with --hostname and a name in a zone that is."
fi
hostLabels="${publicHostname%."$zoneName"}"
if [[ "$hostLabels" == *.* ]]; then
  warn "$publicHostname sits two levels below $zoneName. Cloudflare's free certificate covers one level only, so browsers may reject it. A name like ${hostLabels//./-}.$zoneName avoids that."
fi

# ----------------------------------------------------------- cloudflared ---
say "cloudflared"
if ! command -v cloudflared >/dev/null 2>&1; then
  command -v brew >/dev/null 2>&1 || die "Homebrew is not on PATH. Install cloudflared manually, then re-run."
  say "Installing cloudflared with Homebrew"
  brew install cloudflared 2>&1 | tee -a "$logFile"
elif command -v brew >/dev/null 2>&1 && brew list cloudflared >/dev/null 2>&1; then
  # Keep cloudflared current. The launch agent is re-installed further down,
  # so the tunnel restarts on the new version in this same run.
  versionBefore="$(cloudflared --version 2>/dev/null | awk '{print $3}')"
  say "Checking for a newer cloudflared"
  brew upgrade cloudflared 2>&1 | tee -a "$logFile" \
    || warn "Homebrew could not update cloudflared. Carrying on with $versionBefore."
  versionAfter="$(cloudflared --version 2>/dev/null | awk '{print $3}')"
  if [[ "$versionAfter" != "$versionBefore" ]]; then
    ok "cloudflared updated from $versionBefore to $versionAfter"
  else
    ok "cloudflared $versionAfter is the newest version Homebrew offers"
  fi
else
  detail "cloudflared was not installed with Homebrew, so this script does not update it."
fi
detail "$(cloudflared --version)"

# ------------------------------------------------------- existing config ---
# A tunnel config that this script did not write may be running some other
# tunnel of yours. Ask now, before anything is created at Cloudflare.
if [[ -f "$configFile" ]] && ! grep -q '02-cloudflare-tunnel.sh' "$configFile"; then
  warn "$configFile exists and was not written by this script. It may belong to another tunnel on this Mac."
  answer=""
  read -r -p "Replace it with the lab's config? A backup is kept next to it. [y/N] " answer || true
  writeDisplayLog "    Replace the existing tunnel config? Answer: ${answer:-none}"
  [[ "$answer" =~ ^[Yy]$ ]] || die "The tunnel config was left as it is, and nothing was created at Cloudflare."
fi

# ------------------------------------------------------------------ login ---
say "Cloudflare login"
if [[ -f "$cfDir/cert.pem" ]]; then
  ok "Account certificate already present at $cfDir/cert.pem"
else
  say "Your browser opens now. Sign in and authorise the zone that contains $publicHostname."
  cloudflared tunnel login
  [[ -f "$cfDir/cert.pem" ]] || die "Login did not produce $cfDir/cert.pem."
fi

# ----------------------------------------------------------------- tunnel ---
say "Tunnel"
# A tunnel whose credentials file is not on this Mac belongs to another Mac, or
# to a setup that was moved away. It may still be serving a lab, so it is never
# deleted or reused from here. This Mac then gets a tunnel with its own name.
wantedTunnelName="$tunnelName"
tunnelId=""
nameSuffix="$(macLabel)"
for nameCandidate in "$wantedTunnelName" "$wantedTunnelName-$nameSuffix" "$wantedTunnelName-$nameSuffix-2" "$wantedTunnelName-$nameSuffix-3"; do
  candidateId="$(tunnelIdFor "$nameCandidate")"
  if [[ -z "$candidateId" ]]; then
    cloudflared tunnel create "$nameCandidate" 2>&1 | tee -a "$logFile"
    candidateId="$(tunnelIdFor "$nameCandidate")"
    [[ -n "$candidateId" ]] || die "Could not determine the ID of tunnel '$nameCandidate'. Check: cloudflared tunnel list"
  fi
  if [[ -f "$cfDir/$candidateId.json" ]]; then
    tunnelName="$nameCandidate"
    tunnelId="$candidateId"
    break
  fi
  detail "Tunnel '$nameCandidate' exists in your Cloudflare account, but its credentials file is not on this Mac."
  detail "It belongs to another Mac or an earlier setup and is left as it is."
  if [[ "$tunnelNameGiven" == "yes" ]]; then
    die "TUNNEL_NAME asks for '$nameCandidate', which this Mac cannot run. Unset TUNNEL_NAME to let the script pick a free name, or copy $cfDir/$candidateId.json here from the Mac that has it."
  fi
done
[[ -n "$tunnelId" ]] || die "No free tunnel name found for this Mac. Check: cloudflared tunnel list, then re-run with TUNNEL_NAME set to a new name."
credentialsFile="$cfDir/$tunnelId.json"
ok "Tunnel '$tunnelName' for this Mac"
detail "Tunnel ID: $tunnelId"
saveTunnelState "$publicHostname" "$tunnelName" "$tunnelId"
detail "Hostname and tunnel name saved to $tunnelStateFile"

# ----------------------------------------------------------------- config ---
say "Writing $configFile"
if [[ -f "$configFile" ]]; then
  cp "$configFile" "$configFile.bak-$timeStamp"
  detail "Existing config backed up to $configFile.bak-$timeStamp"
fi
cat > "$configFile" << EOF
# Managed by $projectDir/scripts/02-cloudflare-tunnel.sh
# Public hostname -> Fleet lab on this Mac. TLS to the origin is verified
# against the fleetlab self-signed certificate (no noTLSVerify).
tunnel: $tunnelId
credentials-file: $credentialsFile

ingress:
  - hostname: $publicHostname
    service: $originUrl
    originRequest:
      originServerName: localhost
      caPool: $caFile
  - service: http_status:404
EOF
cp "$configFile" "$projectDir/cloudflared/config.yml"

# --------------------------------------------------------------- validate ---
say "Validating ingress rules"
cloudflared tunnel ingress validate 2>&1 | tee -a "$logFile"
cloudflared tunnel ingress rule "https://$publicHostname" 2>&1 | tee -a "$logFile"

# -------------------------------------------------------------------- dns ---
say "DNS route for $publicHostname"
routeResult=ok
routeOutput="$(cloudflared tunnel route dns "$tunnelName" "$publicHostname" 2>&1)" || routeResult=failed
printf '%s\n' "$routeOutput" | tee -a "$logFile"
if [[ "$routeResult" != "ok" ]]; then
  # A deleted tunnel leaves its DNS record behind, and Cloudflare refuses a second
  # record with the same name. What the old record points at cannot be read from
  # here, so replacing it takes a yes from you.
  grep -qi 'already exists' <<< "$routeOutput" \
    || die "Could not create the DNS record. See the lines above."
  warn "$publicHostname already has a DNS record, and it does not point at this tunnel."
  detail "The usual cause is a record left behind by an earlier tunnel that has since been deleted."
  detail "If another Mac serves $publicHostname through its own tunnel, a yes takes the address away from it."
  if [[ "$overwriteDns" != "yes" ]]; then
    answer=""
    read -r -p "Replace that record so $publicHostname points at tunnel '$tunnelName'? [y/N] " answer || true
    writeDisplayLog "    Replace the existing DNS record? Answer: ${answer:-none}"
    [[ "$answer" =~ ^[Yy]$ ]] \
      || die "The DNS record was left as it is. Remove it in the Cloudflare dashboard, or re-run this script with --overwrite-dns."
  fi
  cloudflared tunnel route dns --overwrite-dns "$tunnelName" "$publicHostname" 2>&1 | tee -a "$logFile" \
    || die "Could not replace the DNS record. See the lines above."
  ok "The DNS record for $publicHostname now points at tunnel '$tunnelName'"
fi

# ---------------------------------------------------------------- service ---
say "Launch agent"
# cloudflared's own "service install" agent did not connect the tunnel on this Mac,
# so the lab uses its own agent that runs the tunnel explicitly and logs into the project.
# The list goes into a variable first. With pipefail, "launchctl list | grep -q"
# can report no match when grep finds the label and exits before launchctl has
# finished writing.
loadedAgents="$(launchctl list 2>/dev/null || true)"
if grep -q 'com.cloudflare.cloudflared' <<< "$loadedAgents"; then
  say "Removing the stock cloudflared launch agent"
  cloudflared service uninstall 2>&1 | tee -a "$logFile" || true
fi
cloudflaredPath="$(command -v cloudflared)"
agentLabel="tech.macmol.fleetlab.tunnel"
agentPlist="$HOME/Library/LaunchAgents/$agentLabel.plist"
# The agent's own log must not sit in the project folder. macOS protects
# ~/Documents, ~/Desktop and ~/Downloads from background processes, and an
# agent whose log path is in there never starts.
agentLogDir="$HOME/Library/Logs/fleet-lab"
mkdir -p "$HOME/Library/LaunchAgents" "$agentLogDir"
cat > "$agentPlist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$agentLabel</string>
  <key>ProgramArguments</key>
  <array>
    <string>$cloudflaredPath</string>
    <string>tunnel</string>
    <string>--config</string>
    <string>$configFile</string>
    <string>run</string>
    <string>$tunnelName</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$agentLogDir/cloudflared.out.log</string>
  <key>StandardErrorPath</key><string>$agentLogDir/cloudflared.err.log</string>
</dict>
</plist>
PLIST
plutil -lint "$agentPlist" | tee -a "$logFile"
# bootout returns before the old instance is gone, and bootstrap fails with
# "Input/output error" while it is still registered, so wait for it to disappear.
launchctl bootout "gui/$(id -u)/$agentLabel" 2>/dev/null || true
for _ in $(seq 1 20); do
  launchctl print "gui/$(id -u)/$agentLabel" >/dev/null 2>&1 || break
  sleep 0.5
done
launchctl bootstrap "gui/$(id -u)" "$agentPlist"
agentState=""
for _ in $(seq 1 10); do
  agentState="$(launchctl print "gui/$(id -u)/$agentLabel" 2>/dev/null | awk -F' = ' '/^[[:space:]]*state = /{print $2; exit}')"
  [[ "$agentState" == "running" ]] && break
  sleep 1
done
[[ "$agentState" == "running" ]] \
  || die "The launch agent is loaded but cloudflared is not running (state '${agentState:-unknown}'). Look at: launchctl print gui/$(id -u)/$agentLabel"
ok "Launch agent $agentLabel is running; tunnel log: $agentLogDir/cloudflared.err.log"

# ------------------------------------------------------------ public check ---
say "Waiting for https://$publicHostname/healthz"
publicCode=""
for _ in $(seq 1 30); do
  publicCode="$(httpCode "https://$publicHostname/healthz")"
  [[ "$publicCode" == "200" ]] && break
  sleep 4
done
if [[ "$publicCode" == "200" ]]; then
  ok "Public URL is live: https://$publicHostname"
  say "Next: open https://$publicHostname, create the admin account, and set the Fleet server URL to https://$publicHostname"
else
  warn "The public URL did not answer 200 yet (last code '$publicCode')."
  detail "Check: cloudflared tunnel info $tunnelName   and   tail $agentLogDir/cloudflared.err.log"
  detail "A newly activated Cloudflare zone can also need time before its edge certificate is issued."
  exit 1
fi
say "Then run: $projectDir/scripts/03-verify.sh"

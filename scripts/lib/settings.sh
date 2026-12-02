#!/usr/bin/env bash
# settings.sh - the two names that differ from Mac to Mac: the public hostname
# of the lab and the name of its Cloudflare tunnel. No script has them built in.
#
# Where they come from, first hit wins:
#   1. the environment: PUBLIC_HOSTNAME, TUNNEL_NAME
#   2. logs/tunnel-state.txt, which 02-cloudflare-tunnel.sh writes
#   3. hostname only: a ~/.cloudflared/config.yml that 02-cloudflare-tunnel.sh wrote earlier
#
# 02-cloudflare-tunnel.sh asks for the hostname when none of these has it. The
# tunnel name starts as "fleet-lab". The calling script sets projectDir first.
# Source this file; do not run it.

tunnelStateFile="$projectDir/logs/tunnel-state.txt"
defaultTunnelName="fleet-lab"
publicHostname=""
hostnameSource=""
tunnelName=""
tunnelNameGiven="no"

# This Mac's name in a form a tunnel or stack name can carry: lowercase letters, digits, hyphens.
macLabel() {
  local rawName
  rawName="$(scutil --get LocalHostName 2>/dev/null || hostname -s 2>/dev/null || echo mac)"
  printf '%s' "$rawName" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E -e 's/-+/-/g' -e 's/^-//' -e 's/-$//'
}

# tunnelStateValue <key>: one value from logs/tunnel-state.txt, empty if absent.
tunnelStateValue() {
  grep -E "^$1:" "$tunnelStateFile" 2>/dev/null | head -1 | sed -e "s/^$1: *//" || true
}

# The hostname from a tunnel config that script 02 wrote on this Mac earlier.
# A config that something else wrote is not ours to read names from.
hostnameFromTunnelConfig() {
  local configPath="$HOME/.cloudflared/config.yml"
  grep -q '02-cloudflare-tunnel.sh' "$configPath" 2>/dev/null || return 0
  grep -E '^[[:space:]]*-[[:space:]]*hostname:' "$configPath" 2>/dev/null | head -1 \
    | sed -E -e 's/^.*hostname:[[:space:]]*//' -e 's/[[:space:]]*$//' || true
}

loadLabSettings() {
  publicHostname="${PUBLIC_HOSTNAME:-}"
  hostnameSource="PUBLIC_HOSTNAME"
  if [[ -z "$publicHostname" ]]; then
    publicHostname="$(tunnelStateValue publicHostname)"
    hostnameSource="logs/tunnel-state.txt"
  fi
  if [[ -z "$publicHostname" ]]; then
    publicHostname="$(hostnameFromTunnelConfig)"
    hostnameSource="the tunnel config already on this Mac"
  fi
  if [[ -z "$publicHostname" ]]; then hostnameSource=""; fi

  tunnelName="${TUNNEL_NAME:-}"
  tunnelNameGiven="yes"
  if [[ -z "$tunnelName" ]]; then
    tunnelNameGiven="no"
    tunnelName="$(tunnelStateValue tunnelName)"
  fi
  if [[ -z "$tunnelName" ]]; then tunnelName="$defaultTunnelName"; fi
}

# saveTunnelState <public hostname> <tunnel name> <tunnel ID>
saveTunnelState() {
  mkdir -p "$(dirname "$tunnelStateFile")"
  {
    echo "generated:      $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "publicHostname: $1"
    echo "tunnelName:     $2"
    echo "tunnelId:       $3"
  } > "$tunnelStateFile"
}

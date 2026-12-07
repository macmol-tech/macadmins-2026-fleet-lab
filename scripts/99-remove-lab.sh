#!/usr/bin/env bash
# 99-remove-lab.sh
#
# Takes the Fleet lab off this Mac, so that scripts 01 to 06 can build it again
# from nothing. It lists what it found, asks once, then works through the list.
#
# Without options it removes the lab on this Mac:
#   1. The tunnel's launch agent and its log folder
#   2. This Mac's Cloudflare tunnel, with its config and credentials file.
#      A tunnel whose credentials file is not on this Mac belongs to another Mac
#      and is left alone.
#   3. The Fleet containers, their five data volumes and the lab network
#   4. The access key this lab used for its S3 bucket
#   5. ~/fleet-lab
#
# The Fleet data volumes are deleted for good. Every file, on the other hand, is
# moved to ~/fleet-lab.old-<timestamp> and not deleted, so the licence key in
# .env and the database dumps stay within reach until you remove that folder.
#
# Options add to that:
#   --aws     also delete the AWS storage: the access keys of both IAM users, the
#             CloudFormation stack and both buckets with everything in them.
#             Asks again, and wants the stack name typed.
#   --tools   also offer to uninstall what the scripts installed: fleetctl, the
#             lab's AutoPkg settings, AutoPkg, cloudflared, the GitHub CLI, the
#             AWS CLI, Node.js and Apple container. One question each, because other work on this
#             Mac may need them.
#   --all     --aws and --tools, plus the Cloudflare login (cert.pem) and the
#             settings the scripts saved in logs/ (hostname, tunnel name, region)
#   --check   show what would be removed and change nothing
#   --region NAME, --profile NAME   as in 05-aws-s3-storage.sh
#
# Usage:
#   scripts/99-remove-lab.sh --check
#   scripts/99-remove-lab.sh
#   scripts/99-remove-lab.sh --all
#
# What it cannot remove: the DNS record of the public hostname (cloudflared has
# no command for that; script 02 asks before it replaces the record), rules you
# added in the Cloudflare dashboard, the GitOps repository and its secrets, the
# push certificate at Apple, Rosetta and Homebrew.
# Safe to run again: it only acts on what it still finds.

set -euo pipefail

labDir="${FLEET_LAB_DIR:-$HOME/fleet-lab}"
stackName="${STACK_NAME:-}"
recipeId="${RECIPE_ID:-com.github.fleet.GoogleChrome}"
dnsDomain="${DNS_DOMAIN:-test}"
defaultRegion="eu-central-1"
awsRegion=""
awsProfile="${AWS_PROFILE:-}"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
logDir="$projectDir/logs"
timeStamp="$(date +%Y%m%d-%H%M%S)"
logFile="$logDir/99-remove-$timeStamp.log"
s3StateFile="$logDir/s3-state.txt"
backupDir="$HOME/fleet-lab.old-$timeStamp"
cfDir="$HOME/.cloudflared"
configFile="$cfDir/config.yml"
agentLabel="tech.macmol.fleetlab.tunnel"
agentPlist="$HOME/Library/LaunchAgents/$agentLabel.plist"
agentLogDir="$HOME/Library/Logs/fleet-lab"
labContainers="fleet fleet-redis fleet-mysql"
labVolumes="fleet-mysql fleet-redis fleet-data fleet-logs fleet-vulndb"
labNetwork="fleet-net"
containerConfig="$HOME/.config/container/config.toml"
prefDomain="com.github.autopkg"
autopkgRepoDir="$HOME/Library/AutoPkg/RecipeRepos/com.github.autopkg.fleet-recipes"
overrideDir="$HOME/Library/AutoPkg/RecipeOverrides"
autopkgKeys="FLEET_API_BASE FLEET_TEAM_ID FLEET_API_TOKEN AWS_S3_BUCKET AWS_CLOUDFRONT_DOMAIN AWS_DEFAULT_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY FLEET_GITOPS_REPO_URL FLEET_GITOPS_GITHUB_TOKEN"
checkOnly=no
removeAws=no
removeTools=no
removeAll=no
failures=0
movedAnything=no

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)   checkOnly=yes ;;
    --aws)     removeAws=yes ;;
    --tools)   removeTools=yes ;;
    --all)     removeAll=yes; removeAws=yes; removeTools=yes ;;
    --region)  shift; awsRegion="${1:?--region needs a value}" ;;
    --profile) shift; awsProfile="${1:?--profile needs a value}" ;;
    *) echo "Unknown option: $1 (use --check, --aws, --tools, --all, --region or --profile)"; exit 2 ;;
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

# ---------------------------------------------------------------- helpers ---
# askYes <question>: true on y or Y. The answer goes into the log.
askYes() {
  local answer=""
  read -r -p "$1 [y/N] " answer || true
  writeDisplayLog "    $1 Answer: ${answer:-none}"
  [[ "$answer" =~ ^[Yy]$ ]]
}

noteFailure() {
  problem "$*"
  failures=$((failures + 1))
}

# moveAside <path> [folder inside the backup]: move, never delete.
moveAside() {
  local targetDir="$backupDir"
  [[ -e "$1" ]] || return 0
  if [[ -n "${2:-}" ]]; then targetDir="$backupDir/$2"; fi
  mkdir -p "$targetDir"
  chmod 700 "$backupDir"
  mv "$1" "$targetDir/"
  movedAnything=yes
  detail "Moved $1 to $targetDir/"
}

stateValue() {
  grep -E "^$1:" "$s3StateFile" 2>/dev/null | head -1 | awk '{print $2}' || true
}

envValue() {
  grep -E "^$1=" "$labDir/.env" 2>/dev/null | head -1 | cut -d= -f2- || true
}

awsCmd() {
  if [[ -n "$awsProfile" ]]; then
    aws --profile "$awsProfile" --region "$awsRegion" "$@"
  else
    aws --region "$awsRegion" "$@"
  fi
}

readIdentity() {
  accountId="$(awsCmd sts get-caller-identity --query Account --output text 2>/dev/null || true)"
  [[ -n "$accountId" && "$accountId" != "None" ]]
}

# True when there is a working AWS session. Signs in once if there is none.
awsSessionState="unknown"
ensureAwsSession() {
  if [[ "$awsSessionState" == "unknown" ]]; then
    awsSessionState="none"
    if ! command -v aws >/dev/null 2>&1; then
      detail "The AWS CLI is not installed."
    elif readIdentity; then
      awsSessionState="ok"
    elif [[ "$checkOnly" == "no" ]]; then
      say "No working AWS session. Starting 'aws login'; your browser opens for the AWS console sign-in."
      detail "If it asks for a region, enter $awsRegion."
      if [[ -n "$awsProfile" ]]; then aws login --profile "$awsProfile" || true; else aws login || true; fi
      if readIdentity; then awsSessionState="ok"; fi
    fi
  fi
  [[ "$awsSessionState" == "ok" ]]
}

# deleteAccessKey <IAM user> <key ID>
deleteAccessKey() {
  if awsCmd iam delete-access-key --user-name "$1" --access-key-id "$2" >> "$logFile" 2>&1; then
    ok "Deleted access key $2 of IAM user $1"
  else
    noteFailure "Could not delete access key $2 of IAM user $1. The reason is in $logFile."
  fi
}

containerReady() {
  container ls -a >/dev/null 2>&1
}

listed() {
  awk 'NR>1 {print $1}' | grep -qx "$1"
}

# Names from $2 (a word list) that "container $1 ls" still shows.
stillThere() {
  local listing name found=""
  case "$1" in
    containers) listing="$(container ls -a 2>/dev/null || true)" ;;
    volumes)    listing="$(container volume ls 2>/dev/null || true)" ;;
    networks)   listing="$(container network ls 2>/dev/null || true)" ;;
  esac
  for name in $2; do
    if listed "$name" <<< "$listing"; then found="$found $name"; fi
  done
  printf '%s' "${found# }"
}

brewHas() {
  command -v brew >/dev/null 2>&1 && brew list "$@" >/dev/null 2>&1
}

autopkgPrefSet() {
  defaults read "$prefDomain" "$1" >/dev/null 2>&1
}

findOverride() {
  grep -l -r -F "$recipeId" "$overrideDir" 2>/dev/null | head -1 || true
}

# AWS stack and region, found the way script 05 finds them.
if [[ -z "$stackName" ]]; then stackName="$(stateValue stackName)"; fi
if [[ -z "$stackName" ]]; then stackName="fleet-lab-s3"; fi
if [[ -z "$awsRegion" ]]; then awsRegion="$(stateValue awsRegion)"; fi
if [[ -z "$awsRegion" ]]; then awsRegion="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"; fi
if [[ -z "$awsRegion" ]]; then awsRegion="$defaultRegion"; fi
accountId=""

# ------------------------------------------------------------------ survey ---
say "Looking for the lab on this Mac ($(hostname))"
foundSomething=no

agentPresent=no
if [[ -f "$agentPlist" ]] || launchctl print "gui/$(id -u)/$agentLabel" >/dev/null 2>&1; then
  agentPresent=yes
  foundSomething=yes
  detail "Launch agent $agentLabel"
fi
if [[ -d "$agentLogDir" ]]; then
  foundSomething=yes
  detail "Tunnel logs in $agentLogDir"
fi

# The lab's tunnel: the ID script 02 saved, or the one in the config it wrote.
configIsOurs=no
if grep -q '02-cloudflare-tunnel.sh' "$configFile" 2>/dev/null; then configIsOurs=yes; fi
tunnelId="$(tunnelStateValue tunnelId)"
if [[ -z "$tunnelId" && "$configIsOurs" == "yes" ]]; then
  tunnelId="$(grep -E '^tunnel:' "$configFile" | head -1 | awk '{print $2}' || true)"
fi
tunnelIsHere=no
if [[ -n "$tunnelId" && -f "$cfDir/$tunnelId.json" ]]; then
  tunnelIsHere=yes
  foundSomething=yes
  detail "Cloudflare tunnel '$tunnelName' ($tunnelId), which runs from this Mac"
elif [[ -n "$tunnelId" ]]; then
  detail "Tunnel $tunnelId is named in the saved settings, but its credentials file is not on this Mac. It is left alone."
fi
if [[ "$configIsOurs" == "yes" ]]; then
  foundSomething=yes
  detail "Tunnel config $configFile"
elif [[ -f "$configFile" ]]; then
  detail "$configFile was not written by script 02. It is left alone."
fi
if [[ "$removeAll" == "yes" && -f "$cfDir/cert.pem" ]]; then
  foundSomething=yes
  detail "Cloudflare login $cfDir/cert.pem (--all)"
fi

containerState="missing"
foundContainers=""
foundVolumes=""
foundNetworks=""
if command -v container >/dev/null 2>&1; then
  if containerReady; then
    containerState="ready"
    foundContainers="$(stillThere containers "$labContainers")"
    foundVolumes="$(stillThere volumes "$labVolumes")"
    foundNetworks="$(stillThere networks "$labNetwork")"
    if [[ -n "$foundContainers" ]]; then foundSomething=yes; detail "Containers: $foundContainers"; fi
    if [[ -n "$foundVolumes" ]]; then foundSomething=yes; detail "Data volumes: $foundVolumes"; fi
    if [[ -n "$foundNetworks" ]]; then foundSomething=yes; detail "Network: $foundNetworks"; fi
  else
    containerState="stopped"
    foundSomething=yes
    detail "Apple container is installed but not running, so its containers and volumes cannot be listed yet."
  fi
else
  detail "Apple container is not installed, so there are no Fleet containers or volumes."
fi

labKeyId="$(envValue FLEET_S3_SOFTWARE_INSTALLERS_ACCESS_KEY_ID)"
labKeyUser="$(stateValue fleetServerUser)"
if [[ -n "$labKeyId" && "$removeAws" == "no" ]]; then
  foundSomething=yes
  detail "S3 access key $labKeyId of this lab"
fi
if [[ -d "$labDir" ]]; then
  foundSomething=yes
  detail "Lab folder $labDir"
fi
if [[ -d "$projectDir/cloudflared" ]]; then
  foundSomething=yes
  detail "Copy of the tunnel config in $projectDir/cloudflared"
fi
if [[ "$removeAws" == "yes" ]]; then
  detail "AWS storage: stack $stackName in $awsRegion, looked up further down (--aws)"
fi
if [[ "$removeTools" == "yes" ]]; then
  detail "Installed tools: one question each, further down (--tools)"
fi

if [[ "$foundSomething" == "no" && "$removeAws" == "no" && "$removeTools" == "no" ]]; then
  ok "Nothing of the lab is on this Mac."
  detail "Log written to $logFile"
  exit 0
fi

if [[ "$checkOnly" == "yes" ]]; then
  if [[ "$removeAws" == "yes" ]]; then
    say "AWS storage (--aws)"
    if command -v aws >/dev/null 2>&1 && readIdentity; then
      checkState="$(awsCmd cloudformation describe-stacks --stack-name "$stackName" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
      detail "AWS account $accountId, region $awsRegion"
      detail "Stack $stackName: ${checkState:-not found in this region}"
      detail "Buckets on record: $(stateValue fleetServerBucket) $(stateValue autopkgBucket)"
    else
      detail "No working AWS session, so the stack cannot be looked up in a check. Sign in with: aws login"
    fi
  fi
  if [[ "$removeTools" == "yes" ]]; then
    say "Installed tools (--tools)"
    toolList=""
    if command -v npm >/dev/null 2>&1 && npm ls -g fleetctl >/dev/null 2>&1; then toolList="$toolList fleetctl,"; fi
    if brewHas --cask autopkg || [[ -d /Library/AutoPkg ]]; then toolList="$toolList AutoPkg,"; fi
    if brewHas cloudflared; then toolList="$toolList cloudflared,"; fi
    if brewHas gh; then toolList="$toolList the GitHub CLI,"; fi
    if brewHas awscli; then toolList="$toolList the AWS CLI,"; fi
    if brewHas node; then toolList="$toolList Node.js,"; fi
    if command -v container >/dev/null 2>&1; then toolList="$toolList Apple container,"; fi
    toolList="${toolList# }"
    detail "Would ask about: ${toolList%,}"
    if [[ -d "$autopkgRepoDir" ]] || autopkgPrefSet FLEET_API_BASE; then
      detail "Would also ask about the lab's AutoPkg settings."
    fi
  fi
  say "Check only: nothing was changed"
  detail "Files would move to a folder like $backupDir. The data volumes would be deleted for good."
  detail "Log written to $logFile"
  exit 0
fi

# --------------------------------------------------------------- question ---
if [[ "$foundSomething" == "yes" ]]; then
  warn "The Fleet database goes for good: the admin account, API tokens, enroll secrets, host records and the Apple MDM setup."
  detail "Files are moved to $backupDir, not deleted."
  askYes "Remove the lab from this Mac?" \
    || { detail "Nothing was changed."; exit 0; }
fi

# ------------------------------------------------------------ launch agent ---
if [[ "$agentPresent" == "yes" || -d "$agentLogDir" ]]; then
  say "Launch agent"
  launchctl bootout "gui/$(id -u)/$agentLabel" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl print "gui/$(id -u)/$agentLabel" >/dev/null 2>&1 || break
    sleep 1
  done
  if launchctl print "gui/$(id -u)/$agentLabel" >/dev/null 2>&1; then
    noteFailure "The launch agent $agentLabel is still loaded. Check: launchctl print gui/$(id -u)/$agentLabel"
  else
    ok "The tunnel's launch agent is stopped"
  fi
  moveAside "$agentPlist" launch-agent
  moveAside "$agentLogDir" launch-agent
fi

# ------------------------------------------------------------------ tunnel ---
tunnelGone=yes
if [[ "$tunnelIsHere" == "yes" ]]; then
  say "Cloudflare tunnel '$tunnelName'"
  tunnelGone=no
  if ! command -v cloudflared >/dev/null 2>&1; then
    noteFailure "cloudflared is not installed, so tunnel $tunnelId stays in your Cloudflare account. Delete it in the dashboard (Networking > Tunnels)."
  elif [[ ! -f "$cfDir/cert.pem" ]]; then
    noteFailure "$cfDir/cert.pem is missing, so tunnel $tunnelId cannot be deleted from here. Run 'cloudflared tunnel login', then re-run this script."
  elif cloudflared tunnel delete "$tunnelId" >> "$logFile" 2>&1; then
    tunnelGone=yes
  else
    # A tunnel that still counts a connection refuses a plain delete for a few seconds.
    detail "Cloudflare still counts a connection on the tunnel. Trying again with -f."
    sleep 5
    if cloudflared tunnel delete -f "$tunnelId" >> "$logFile" 2>&1; then
      tunnelGone=yes
    else
      noteFailure "Could not delete tunnel $tunnelId. The reason is in $logFile. Its config and credentials stay in place so that a re-run can try again."
    fi
  fi
  if [[ "$tunnelGone" == "yes" ]]; then
    ok "Tunnel $tunnelId deleted from your Cloudflare account"
    if [[ -n "$publicHostname" ]]; then
      detail "The DNS record of $publicHostname stays and now points at nothing."
      detail "Script 02 asks before it replaces it. Nothing else has to be done about it."
    fi
    moveAside "$cfDir/$tunnelId.json" cloudflared
    # The saved settings keep the hostname and the tunnel name for the next build.
    if [[ -n "$publicHostname" && "$removeAll" == "no" ]]; then
      saveTunnelState "$publicHostname" "$tunnelName" ""
    fi
  fi
fi
if [[ "$tunnelGone" == "yes" ]]; then
  if [[ "$configIsOurs" == "yes" ]]; then moveAside "$configFile" cloudflared; fi
  # Backups script 02 made of its own earlier configs. Other backups are not ours.
  for oldConfig in "$cfDir"/config.yml.bak-*; do
    [[ -f "$oldConfig" ]] || continue
    if grep -q '02-cloudflare-tunnel.sh' "$oldConfig"; then moveAside "$oldConfig" cloudflared; fi
  done
  moveAside "$projectDir/cloudflared" cloudflared/copy-in-project
  if [[ "$removeAll" == "yes" ]]; then
    moveAside "$cfDir/cert.pem" cloudflared
  fi
  rmdir "$cfDir" 2>/dev/null || true
fi

# -------------------------------------------------------------- containers ---
if [[ "$containerState" != "missing" ]]; then
  say "Fleet containers, volumes and network"
  if [[ "$containerState" == "stopped" ]]; then
    detail "Starting Apple container to see what is there"
    container system start 2>&1 | tee -a "$logFile" || true
  fi
  if containerReady; then
    for name in $labContainers; do
      container stop "$name" >/dev/null 2>&1 || true
      container rm "$name" >/dev/null 2>&1 || true
    done
    for name in $labVolumes; do
      container volume rm "$name" >/dev/null 2>&1 || true
    done
    container network rm "$labNetwork" >/dev/null 2>&1 || container network delete "$labNetwork" >/dev/null 2>&1 || true
    leftContainers="$(stillThere containers "$labContainers")"
    leftVolumes="$(stillThere volumes "$labVolumes")"
    leftNetworks="$(stillThere networks "$labNetwork")"
    if [[ -n "$leftContainers$leftVolumes" ]]; then
      noteFailure "Still there: $leftContainers $leftVolumes. Check: container ls -a and container volume ls"
    else
      ok "No Fleet containers or data volumes are left"
    fi
    if [[ -n "$leftNetworks" ]]; then
      warn "The network $labNetwork is still there. It holds no data; remove it with: container network rm $labNetwork"
    fi
  else
    noteFailure "Apple container does not answer, so the Fleet containers and volumes could not be removed. Check: container system status"
  fi
fi

# ------------------------------------------------------------ S3 access key ---
# The lab's .env is about to move away, and script 05 creates a new key for the
# next lab. An IAM user holds two keys at most, so this one goes now.
if [[ -n "$labKeyId" && "$removeAws" == "no" ]]; then
  say "S3 access key of this lab"
  if ensureAwsSession; then
    if [[ -z "$labKeyUser" ]]; then
      labKeyUser="$(awsCmd iam get-access-key-last-used --access-key-id "$labKeyId" --query UserName --output text 2>/dev/null || true)"
    fi
    if [[ -n "$labKeyUser" && "$labKeyUser" != "None" ]]; then
      deleteAccessKey "$labKeyUser" "$labKeyId"
    else
      warn "Could not find the IAM user of access key $labKeyId, so the key stays active."
    fi
  else
    warn "No AWS session, so access key $labKeyId stays active. Delete it later with:"
    detail "aws iam delete-access-key --user-name ${labKeyUser:-USER_NAME} --access-key-id $labKeyId"
  fi
fi

# -------------------------------------------------------------- lab folder ---
if [[ -d "$labDir" ]]; then
  say "Lab folder"
  moveAside "$labDir"
  detail "The licence key is in $backupDir/$(basename "$labDir")/.env, as FLEET_LICENSE_KEY."
fi

# ------------------------------------------------------------- AWS storage ---
awsRemoved=no
if [[ "$removeAws" == "yes" ]]; then
  say "AWS storage"
  if ! ensureAwsSession; then
    noteFailure "No working AWS session, so the AWS storage was not touched. Sign in with 'aws login', then re-run with --aws."
  else
    savedAccount="$(stateValue awsAccount)"
    stackState="$(awsCmd cloudformation describe-stacks --stack-name "$stackName" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
    stackOutput() {
      awsCmd cloudformation describe-stacks --stack-name "$stackName" \
        --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null || true
    }
    serverBucket="$(stateValue fleetServerBucket)"
    stagingBucket="$(stateValue autopkgBucket)"
    serverUser="$(stateValue fleetServerUser)"
    stagingUser="$(stateValue autopkgUser)"
    if [[ -n "$stackState" && "$stackState" != "None" ]]; then
      serverBucket="$(stackOutput FleetServerBucketName)"
      stagingBucket="$(stackOutput AutopkgBucketName)"
      serverUser="$(stackOutput FleetServerUserName)"
      stagingUser="$(stackOutput AutopkgUserName)"
    else
      stackState=""
    fi
    awsTargets=""
    for name in "$serverBucket" "$stagingBucket" "$serverUser" "$stagingUser"; do
      if [[ -n "$name" && "$name" != "none" && "$name" != "None" ]]; then awsTargets="$awsTargets $name"; fi
    done
    if [[ -n "$savedAccount" && "$savedAccount" != "$accountId" ]]; then
      noteFailure "You are signed in to AWS account $accountId, but this lab's storage is in account $savedAccount. Nothing was touched. Sign in to that account, or use --profile."
    elif [[ -z "$stackState" && -z "$awsTargets" ]]; then
      detail "No stack $stackName in $awsRegion and no saved bucket names. Nothing to remove."
      detail "If the stack lives in another region, re-run with --aws --region NAME."
    else
      detail "AWS account: $accountId   Region: $awsRegion"
      detail "Stack:   $stackName (${stackState:-not there any more})"
      detail "Buckets: ${serverBucket:-none} ${stagingBucket:-}"
      detail "Users:   ${serverUser:-none} ${stagingUser:-}"
      warn "Every lab that uses this stack loses its storage, on any Mac. The installers in the buckets are deleted for good."
      typedName=""
      read -r -p "Type the stack name ($stackName) to delete all of it: " typedName || true
      writeDisplayLog "    Stack name typed: ${typedName:-none}"
      if [[ "$typedName" != "$stackName" ]]; then
        detail "The AWS storage was left as it is."
      else
        awsOk=yes
        for userName in "$serverUser" "$stagingUser"; do
          [[ -n "$userName" && "$userName" != "none" && "$userName" != "None" ]] || continue
          keyIds="$(awsCmd iam list-access-keys --user-name "$userName" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null || true)"
          for keyId in $keyIds; do
            [[ "$keyId" == "None" ]] || deleteAccessKey "$userName" "$keyId"
          done
        done
        if [[ -n "$stackState" ]]; then
          detail "Deleting the stack. CloudFront makes this take several minutes."
          awsCmd cloudformation delete-stack --stack-name "$stackName" >> "$logFile" 2>&1 || true
          if awsCmd cloudformation wait stack-delete-complete --stack-name "$stackName" >> "$logFile" 2>&1; then
            ok "Stack $stackName deleted"
          else
            awsOk=no
            noteFailure "The stack $stackName did not finish deleting. Look at its events in the CloudFormation console, then re-run with --aws."
          fi
        fi
        # The template keeps the buckets when the stack goes, so they are removed here.
        if [[ "$awsOk" == "yes" ]]; then
          for bucketName in "$serverBucket" "$stagingBucket"; do
            [[ -n "$bucketName" && "$bucketName" != "none" && "$bucketName" != "None" ]] || continue
            if ! awsCmd s3api head-bucket --bucket "$bucketName" >/dev/null 2>&1; then
              detail "Bucket $bucketName is already gone"
            elif awsCmd s3 rb "s3://$bucketName" --force >> "$logFile" 2>&1; then
              ok "Bucket $bucketName emptied and deleted"
            else
              awsOk=no
              noteFailure "Could not delete bucket $bucketName. The reason is in $logFile."
            fi
          done
        fi
        if [[ "$awsOk" == "yes" ]]; then
          awsRemoved=yes
          moveAside "$s3StateFile" settings
        fi
      fi
    fi
  fi
fi

# With --aws the lab's own key goes together with the stack. If the stack was
# left in place after all (the stack name was not typed, or AWS said no), the
# key is still there and nothing on this Mac remembers it. Two such leftovers
# and script 05 cannot create a key for the next lab.
if [[ -n "$labKeyId" && "$removeAws" == "yes" && "$awsRemoved" == "no" ]]; then
  say "S3 access key of this lab"
  if ensureAwsSession; then
    if [[ -z "$labKeyUser" ]]; then
      labKeyUser="$(awsCmd iam get-access-key-last-used --access-key-id "$labKeyId" --query UserName --output text 2>/dev/null || true)"
    fi
    if [[ -n "$labKeyUser" && "$labKeyUser" != "None" ]]; then
      deleteAccessKey "$labKeyUser" "$labKeyId"
    else
      warn "Could not find the IAM user of access key $labKeyId, so the key stays active."
    fi
  else
    warn "No AWS session, so access key $labKeyId stays active. Delete it later with:"
    detail "aws iam delete-access-key --user-name ${labKeyUser:-USER_NAME} --access-key-id $labKeyId"
  fi
fi

# ------------------------------------------------------------------- tools ---
if [[ "$removeTools" == "yes" ]]; then
  say "Installed tools"
  detail "Each of these may serve other work on this Mac, so each gets its own question."

  if command -v npm >/dev/null 2>&1 && npm ls -g fleetctl >/dev/null 2>&1; then
    if askYes "Uninstall fleetctl?"; then
      if npm uninstall -g fleetctl >> "$logFile" 2>&1; then ok "fleetctl uninstalled"; else noteFailure "npm could not uninstall fleetctl. See $logFile."; fi
    fi
  fi

  autopkgLabBits=no
  for prefKey in $autopkgKeys; do
    if autopkgPrefSet "$prefKey"; then autopkgLabBits=yes; fi
  done
  overrideFile="$(findOverride)"
  if [[ -d "$autopkgRepoDir" || -n "$overrideFile" ]]; then autopkgLabBits=yes; fi
  if [[ "$autopkgLabBits" == "yes" ]]; then
    detail "The lab's part of AutoPkg: the ten values script 06 wrote into its preferences (Fleet address,"
    detail "tokens, AWS settings), the fleet-recipes repository and the override for $recipeId."
    detail "Your other recipes, repositories and overrides stay."
    if askYes "Remove the lab's AutoPkg settings?"; then
      stagingKeyId="$(defaults read "$prefDomain" AWS_ACCESS_KEY_ID 2>/dev/null || true)"
      stagingKeyUser="$(stateValue autopkgUser)"
      if [[ -n "$stagingKeyId" && "$awsRemoved" == "no" ]]; then
        if ensureAwsSession; then
          if [[ -z "$stagingKeyUser" || "$stagingKeyUser" == "none" ]]; then
            stagingKeyUser="$(awsCmd iam get-access-key-last-used --access-key-id "$stagingKeyId" --query UserName --output text 2>/dev/null || true)"
          fi
          if [[ -n "$stagingKeyUser" && "$stagingKeyUser" != "None" ]]; then
            deleteAccessKey "$stagingKeyUser" "$stagingKeyId"
          else
            warn "Could not find the IAM user of AutoPkg's access key $stagingKeyId, so the key stays active."
          fi
        else
          warn "No AWS session, so AutoPkg's access key $stagingKeyId stays active in AWS."
        fi
      fi
      for prefKey in $autopkgKeys; do
        defaults delete "$prefDomain" "$prefKey" >/dev/null 2>&1 || true
      done
      ok "The lab's values are out of the AutoPkg preferences"
      if [[ -d "$autopkgRepoDir" ]] && command -v autopkg >/dev/null 2>&1; then
        if autopkg repo-delete fleet-recipes >> "$logFile" 2>&1; then
          ok "Repository fleet-recipes removed"
        else
          warn "autopkg could not remove fleet-recipes. See $logFile."
        fi
      fi
      if [[ -n "$overrideFile" ]]; then moveAside "$overrideFile" autopkg; fi
    fi
  fi

  if brewHas --cask autopkg; then
    if askYes "Uninstall AutoPkg itself?"; then
      if brew uninstall --cask autopkg 2>&1 | tee -a "$logFile"; then ok "AutoPkg uninstalled"; else noteFailure "Homebrew could not uninstall AutoPkg."; fi
    fi
  elif [[ -d /Library/AutoPkg ]]; then
    # Installed from AutoPkg's own package, which has no uninstaller. These are the places it writes to.
    detail "Your recipes, overrides and cache in ~/Library/AutoPkg stay."
    if askYes "Uninstall AutoPkg itself? Asks for your admin password."; then
      for daemonName in autopkgserver autopkginstalld; do
        sudo launchctl bootout "system/com.github.autopkg.$daemonName" 2>/dev/null || true
        sudo rm -f "/Library/LaunchDaemons/com.github.autopkg.$daemonName.plist"
      done
      sudo rm -f /usr/local/bin/autopkg
      sudo rm -rf /Library/AutoPkg
      for receiptId in $(pkgutil --pkgs 2>/dev/null | grep -E '^com\.github\.autopkg' || true); do
        sudo pkgutil --forget "$receiptId" >> "$logFile" 2>&1 || true
      done
      if [[ -d /Library/AutoPkg ]]; then noteFailure "/Library/AutoPkg is still there."; else ok "AutoPkg uninstalled"; fi
    fi
  fi

  if brewHas cloudflared; then
    if askYes "Uninstall cloudflared?"; then
      if brew uninstall cloudflared 2>&1 | tee -a "$logFile"; then ok "cloudflared uninstalled"; else noteFailure "Homebrew could not uninstall cloudflared."; fi
    fi
  fi

  if brewHas gh; then
    if askYes "Uninstall the GitHub CLI? Its login on this Mac goes with it."; then
      gh auth logout --hostname github.com >> "$logFile" 2>&1 || true
      if brew uninstall gh 2>&1 | tee -a "$logFile"; then ok "GitHub CLI uninstalled"; else noteFailure "Homebrew could not uninstall the GitHub CLI."; fi
    fi
  fi

  if brewHas awscli; then
    if askYes "Uninstall the AWS CLI?"; then
      if brew uninstall awscli 2>&1 | tee -a "$logFile"; then ok "AWS CLI uninstalled"; else noteFailure "Homebrew could not uninstall the AWS CLI."; fi
    fi
  fi

  if brewHas node; then
    if askYes "Uninstall Node.js? Other command line tools installed through npm stop working."; then
      if brew uninstall node 2>&1 | tee -a "$logFile"; then ok "Node.js uninstalled"; else noteFailure "Homebrew could not uninstall Node.js. Another package may depend on it."; fi
    fi
  fi

  if command -v container >/dev/null 2>&1; then
    otherContainers=""
    if containerReady; then
      otherContainers="$(container ls -a 2>/dev/null | awk 'NR>1 {print $1}' | grep -v -x -E 'fleet|fleet-redis|fleet-mysql' | tr '\n' ' ' || true)"
    fi
    if [[ -n "${otherContainers// /}" ]]; then
      detail "Containers on this Mac that are not the lab's: $otherContainers"
    fi
    if askYes "Uninstall Apple container, with every image, container and volume it holds?"; then
      if container system dns list 2>/dev/null | grep -qw "$dnsDomain"; then
        detail "Removing the local DNS domain .$dnsDomain (asks for your admin password)"
        sudo container system dns delete "$dnsDomain" 2>&1 | tee -a "$logFile" \
          || warn "Could not remove the DNS domain .$dnsDomain."
      fi
      # fleetlab.sh setup added a [dns] section to this file. Only a file that holds nothing else goes.
      if [[ -f "$containerConfig" ]]; then
        otherLines="$(grep -v -E '^[[:space:]]*$|^\[dns\]$|^domain *= *"[^"]*"$' "$containerConfig" || true)"
        if [[ -z "$otherLines" ]]; then
          moveAside "$containerConfig" apple-container
        else
          detail "$containerConfig holds settings besides the lab's DNS domain, so it stays."
        fi
      fi
      container system stop 2>&1 | tee -a "$logFile" || true
      if [[ -x /usr/local/bin/uninstall-container.sh ]]; then
        # -d removes the user data as well. The script may ask for your admin password.
        if /usr/local/bin/uninstall-container.sh -d 2>&1 | tee -a "$logFile"; then
          ok "Apple container uninstalled"
        else
          noteFailure "uninstall-container.sh did not finish. See the lines above."
        fi
      else
        noteFailure "/usr/local/bin/uninstall-container.sh is missing, so Apple container was not uninstalled."
      fi
    fi
  fi
fi

# ---------------------------------------------------------- saved settings ---
if [[ "$removeAll" == "yes" ]]; then
  say "Settings saved in logs/"
  moveAside "$tunnelStateFile" settings
  moveAside "$logDir/lab-state.txt" settings
  moveAside "$logDir/update-history.txt" settings
  if [[ -f "$s3StateFile" ]]; then
    detail "$s3StateFile stays, because the AWS storage is still there and script 05 finds its region in that file."
  fi
fi

# ----------------------------------------------------------------- summary ---
say "Summary"
if [[ "$movedAnything" == "yes" ]]; then
  detail "Everything that was moved is in $backupDir"
  detail "It holds secrets (.env, tunnel credentials). Once you need nothing from it: rm -rf $backupDir"
fi
detail "Not touched, because it lives outside this Mac or serves more than the lab:"
if [[ -n "$publicHostname" ]]; then
  detail "  the DNS record of $publicHostname and any Cloudflare rule for it"
else
  detail "  DNS records and rules in Cloudflare"
fi
detail "  the GitOps repository, its secrets and its workflow"
detail "  the push certificate at Apple, if Apple MDM was set up"
detail "  fleetctl's saved login in ~/.fleet/config (the next 'fleetctl login' replaces it)"
detail "  Rosetta and Homebrew"
if [[ "$removeAws" == "no" ]]; then
  detail "  the AWS storage (stack $stackName); --aws removes it"
fi
if [[ "$removeTools" == "no" ]]; then
  detail "  Apple container, cloudflared, the GitHub CLI, the AWS CLI, Node.js with fleetctl, AutoPkg; --tools offers to uninstall them"
fi
detail "Log written to $logFile"
if (( failures > 0 )); then
  problem "$failures step(s) did not go through. Read the error lines above, then run this script again."
  exit 1
fi
ok "The lab is off this Mac. To build it again: $projectDir/scripts/01-deploy-fleet-lab.sh"

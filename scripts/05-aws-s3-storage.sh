#!/usr/bin/env bash
# 05-aws-s3-storage.sh
#
# Gives the Fleet lab its S3 storage, following
# https://fleetdm.com/docs/configuration/fleet-server-configuration#s-3-software-installers-bucket
#
# What it does, in order:
#   1. Installs the AWS CLI with Homebrew if it is missing, signs you in with
#      "aws login" if there is no working session (opens your browser), and shows
#      which AWS account and region it will use
#   2. Deploys aws/fleet-lab-s3.yaml as a CloudFormation stack (asks first).
#      If you already uploaded the template in the AWS console under the same
#      stack name, this step finds nothing to change and moves on.
#      If the account already has a stack of that name which this lab did not
#      create, it belongs to a lab on another Mac. The script then offers this
#      Mac its own stack, fleet-lab-<name of this Mac>-s3, because two Fleet
#      servers should not share one installers bucket.
#   3. Reads the stack outputs and writes them to logs/s3-state.txt (no secrets)
#   4. Creates an access key for the Fleet server IAM user and writes the
#      FLEET_S3_SOFTWARE_INSTALLERS_* settings into ~/fleet-lab/.env (.env is backed up)
#   5. Patches fleetlab.sh so FLEET_S3_* settings reach the Fleet container
#   6. Recreates the Fleet container through 04-update-fleet.sh --force
#      (database backup first; pulls the image your .env points at)
#   7. Checks that the container has the settings and that the key can reach the bucket
#
# Usage:
#   scripts/05-aws-s3-storage.sh                 run everything
#   scripts/05-aws-s3-storage.sh --check         report only, change nothing
#   scripts/05-aws-s3-storage.sh --region NAME   AWS region of the stack
#   scripts/05-aws-s3-storage.sh --profile NAME  AWS CLI profile with admin rights
#   scripts/05-aws-s3-storage.sh --no-staging    skip the AutoPkg bucket and CloudFront
#
# Region, in this order: --region, the region of the last deployment
# (logs/s3-state.txt), AWS_REGION or AWS_DEFAULT_REGION, the region in your AWS
# CLI configuration, then eu-central-1.
# A re-run therefore finds the stack where it lives without --region.
# Stack name, in this order: STACK_NAME, the last deployment, then fleet-lab-s3.
#
# Secrets: the secret access key goes straight from AWS into ~/fleet-lab/.env.
# It is never printed and never written to the log.
# Safe to re-run. Run it from Terminal on the Mac that runs the lab.

set -euo pipefail

originalArgs=("$@")
labDir="${FLEET_LAB_DIR:-$HOME/fleet-lab}"
stackName="${STACK_NAME:-}"
stackNameSource="STACK_NAME"
defaultStackName="fleet-lab-s3"
defaultNamePrefix="fleet-lab"
namePrefix=""
defaultRegion="eu-central-1"
awsRegion=""
regionSource=""
awsProfile="${AWS_PROFILE:-}"
projectDir="$(cd "$(dirname "$0")/.." && pwd)"
templateFile="$projectDir/aws/fleet-lab-s3.yaml"
patchTool="$projectDir/tools/patchFleetlabS3.py"
logDir="$projectDir/logs"
timeStamp="$(date +%Y%m%d-%H%M%S)"
logFile="$logDir/05-s3-$timeStamp.log"
stateFile="$logDir/s3-state.txt"
loginMinVersion="2.32.0"
checkOnly=no
createStaging=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)      checkOnly=yes ;;
    --no-staging) createStaging=false ;;
    --region)     shift; awsRegion="${1:?--region needs a value}"; regionSource="--region" ;;
    --profile)    shift; awsProfile="${1:?--profile needs a value}" ;;
    *) echo "Unknown option: $1 (use --check, --region, --profile or --no-staging)"; exit 2 ;;
  esac
  shift
done

# savedValue <key>: one value from logs/s3-state.txt, empty if absent.
savedValue() {
  grep -E "^$1:" "$stateFile" 2>/dev/null | head -1 | awk '{print $2}' || true
}

# No --region: look for the stack where the last deployment put it.
if [[ -z "$awsRegion" ]]; then
  awsRegion="$(savedValue awsRegion)"
  regionSource="the last deployment, logs/s3-state.txt"
fi
if [[ -z "$awsRegion" ]]; then
  awsRegion="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  regionSource="the environment"
fi
if [[ -z "$awsRegion" ]]; then
  awsRegion="$defaultRegion"
  regionSource="the default"
fi

# The stack this lab deployed last time, with the name prefix of its buckets and users.
if [[ -z "$stackName" ]]; then
  stackName="$(savedValue stackName)"
  stackNameSource="the last deployment, logs/s3-state.txt"
fi
if [[ -z "$stackName" ]]; then
  stackName="$defaultStackName"
  stackNameSource="the default"
fi
namePrefix="$(savedValue namePrefix)"
if [[ -z "$namePrefix" ]]; then namePrefix="$defaultNamePrefix"; fi

mkdir -p "$logDir"

# shellcheck source=lib/display.sh
source "$projectDir/scripts/lib/display.sh"
displayLog="$logFile"
# shellcheck source=lib/settings.sh
source "$projectDir/scripts/lib/settings.sh"

awsCmd() {
  if [[ -n "$awsProfile" ]]; then
    aws --profile "$awsProfile" --region "$awsRegion" "$@"
  else
    aws --region "$awsRegion" "$@"
  fi
}

envValue() {
  grep -E "^$1=" "$labDir/.env" 2>/dev/null | head -1 | cut -d= -f2- || true
}

# Set KEY=VALUE in .env without passing the value through sed or the log.
setEnvValue() {
  local tmpFile
  tmpFile="$(mktemp "$labDir/.env.tmp.XXXXXX")"
  grep -v -E "^$1=" "$labDir/.env" > "$tmpFile" || true
  if [[ -s "$tmpFile" && -n "$(tail -c 1 "$tmpFile")" ]]; then echo >> "$tmpFile"; fi
  printf '%s=%s\n' "$1" "$2" >> "$tmpFile"
  chmod 600 "$tmpFile"
  mv "$tmpFile" "$labDir/.env"
}

stackOutput() {
  awsCmd cloudformation describe-stacks --stack-name "$stackName" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null || true
}

stackStatus() {
  awsCmd cloudformation describe-stacks --stack-name "$stackName" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true
}

# readStackStatus <stack name>: sets currentStatus to the stack's status, or to
# nothing when there is no such stack. A refusal must never be read as "there
# is no stack": it returns 1 when the organization denies CloudFormation in
# this region, and stops the script on any other answer from AWS.
currentStatus=""
readStackStatus() {
  local awsAnswer
  if awsAnswer="$(awsCmd cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>&1)"; then
    currentStatus="$awsAnswer"
    return 0
  fi
  currentStatus=""
  if grep -q 'does not exist' <<< "$awsAnswer"; then return 0; fi
  writeDisplayLog "    $awsAnswer"
  if grep -q 'service control policy' <<< "$awsAnswer"; then return 1; fi
  die "AWS would not show the stack '$1' in $awsRegion, and nothing was created. Its answer: $(tail -1 <<< "$awsAnswer")"
}

# Without --region, a saved region or one in the environment, take the region
# the AWS CLI is configured with ('aws login' asks for one and saves it).
useConfiguredRegion() {
  local configuredRegion
  [[ "$regionSource" == "the default" ]] || return 0
  if [[ -n "$awsProfile" ]]; then
    configuredRegion="$(aws configure get region --profile "$awsProfile" 2>/dev/null || true)"
  else
    configuredRegion="$(aws configure get region 2>/dev/null || true)"
  fi
  if [[ -n "$configuredRegion" ]]; then
    awsRegion="$configuredRegion"
    regionSource="your AWS CLI configuration"
  fi
}

awsCliVersion() {
  aws --version 2>&1 | grep -oE 'aws-cli/[0-9]+\.[0-9]+\.[0-9]+' | head -1 | cut -d/ -f2 || true
}

# True when version $1 is the same as or newer than version $2 (both as x.y.z).
versionAtLeast() {
  local haveMajor haveMinor havePatch needMajor needMinor needPatch
  IFS=. read -r haveMajor haveMinor havePatch <<< "$1"
  IFS=. read -r needMajor needMinor needPatch <<< "$2"
  [[ "$haveMajor" =~ ^[0-9]+$ && "$haveMinor" =~ ^[0-9]+$ && "$havePatch" =~ ^[0-9]+$ ]] || return 1
  (( haveMajor != needMajor )) && { (( haveMajor > needMajor )); return; }
  (( haveMinor != needMinor )) && { (( haveMinor > needMinor )); return; }
  (( havePatch >= needPatch ))
}

readIdentity() {
  accountId="$(awsCmd sts get-caller-identity --query Account --output text 2>/dev/null || true)"
  callerArn="$(awsCmd sts get-caller-identity --query Arn --output text 2>/dev/null || true)"
  [[ -n "$accountId" && "$accountId" != "None" ]]
}

containerEnv() {
  container exec fleet printenv "$1" 2>/dev/null || true
}

# ------------------------------------------------------------ preflight ---
say "AWS CLI and account"
[[ -f "$labDir/.env" ]] || die "$labDir/.env not found. Deploy the lab first with 01-deploy-fleet-lab.sh."
[[ -f "$templateFile" ]] || die "$templateFile not found."
if ! command -v aws >/dev/null 2>&1; then
  [[ "$checkOnly" == "yes" ]] && die "The AWS CLI is not installed. Install it with: brew install awscli"
  command -v brew >/dev/null 2>&1 || die "The AWS CLI is not installed and Homebrew is not on PATH. Install the AWS CLI, then re-run."
  say "Installing the AWS CLI with Homebrew"
  brew install awscli 2>&1 | tee -a "$logFile"
fi
detail "$(aws --version 2>&1)"
useConfiguredRegion

accountId=""
callerArn=""
if ! readIdentity; then
  if [[ "$checkOnly" == "yes" ]]; then
    die "The AWS CLI has no working session. Run this script without --check to sign in, or run: aws login"
  fi
  # "aws login" signs in with your AWS console login in the browser. It needs AWS CLI 2.32.0 or later.
  cliVersion="$(awsCliVersion)"
  if ! versionAtLeast "$cliVersion" "$loginMinVersion"; then
    say "AWS CLI ${cliVersion:-of unknown version} is older than $loginMinVersion, which 'aws login' needs."
    if command -v brew >/dev/null 2>&1 && brew list awscli >/dev/null 2>&1; then
      say "Updating the AWS CLI with Homebrew"
      brew upgrade awscli 2>&1 | tee -a "$logFile" || true
      cliVersion="$(awsCliVersion)"
    fi
    versionAtLeast "$cliVersion" "$loginMinVersion" \
      || die "Update the AWS CLI to $loginMinVersion or later (it was not installed with Homebrew, so update it the way you installed it), then re-run."
  fi
  say "No working AWS session. Starting 'aws login'; your browser opens for the AWS console sign-in."
  if [[ "$regionSource" == "the default" ]]; then
    detail "If it asks for a region, enter the one the lab's storage should live in, for example $awsRegion."
    detail "An AWS organization may allow only some regions. The script then uses the one you enter."
  else
    detail "If it asks for a region, enter $awsRegion."
  fi
  if [[ -n "$awsProfile" ]]; then
    aws login --profile "$awsProfile" || die "'aws login' did not finish. Run it by hand to see why, then re-run this script."
  else
    aws login || die "'aws login' did not finish. Run it by hand to see why, then re-run this script."
  fi
  useConfiguredRegion
  readIdentity || die "Signed in, but AWS still refuses the session. An IAM user needs the SignInLocalDevelopmentAccess policy for 'aws login'; the root user needs nothing extra."
fi
detail "AWS account: $accountId"
detail "Signed in as: $callerArn"
detail "Region:      $awsRegion (from $regionSource)"

# ---------------------------------------------------------- which stack ---
# A stack with the default name that this lab has no record of was created
# from another Mac. Fleet removes installers from its bucket that its own
# database does not list, so two Fleet servers should not share one bucket.
regionPattern='^[a-z]{2}(-[a-z]+)+-[0-9]+$'
while ! readStackStatus "$stackName"; do
  warn "A service control policy of your AWS organization denies CloudFormation in $awsRegion for this account."
  detail "Nothing was created. Organizations often allow only a few regions."
  [[ "$checkOnly" == "no" ]] || die "Re-run with --region NAME, with a region your organization allows."
  newRegion=""
  read -r -p "Region to use instead, for example eu-north-1 (Enter stops here): " newRegion || true
  writeDisplayLog "    Region to use instead. Answer: ${newRegion:-none}"
  [[ -n "$newRegion" ]] || die "Stopped. Re-run with --region NAME, with a region your organization allows."
  if [[ "$newRegion" =~ $regionPattern ]]; then
    awsRegion="$newRegion"
    regionSource="your answer"
    detail "Region:      $awsRegion (from $regionSource)"
  else
    detail "'$newRegion' does not look like a region name. Examples: eu-north-1, eu-west-1, us-east-1."
  fi
done
if [[ -n "$currentStatus" && "$stackNameSource" == "the default" ]]; then
  existingBucket="$(stackOutput FleetServerBucketName)"
  if [[ -n "$existingBucket" && "$existingBucket" == "$(envValue FLEET_S3_SOFTWARE_INSTALLERS_BUCKET)" ]]; then
    detail "This lab's .env already points at the bucket of '$stackName', so that stack is this lab's."
  else
    macSuffix="$(macLabel | cut -c1-14 | sed -e 's/-$//')"
    ownStackName="$defaultNamePrefix-$macSuffix-s3"
    warn "AWS account $accountId already has a stack '$stackName' in $awsRegion, and this lab has no record of creating it."
    detail "It most likely holds the storage of a lab on another Mac. Fleet removes installers from its"
    detail "bucket that its own database does not list, so two Fleet servers should not share one bucket."
    detail "  1  Separate storage for this Mac, in its own stack '$ownStackName'"
    detail "  2  Use '$stackName'. Right when this Mac is rebuilding the lab that created it."
    if [[ "$checkOnly" == "yes" ]]; then
      detail "A run without --check asks which of the two you want. This check goes on with '$stackName'."
    else
      answer=""
      read -r -p "1 or 2? [1] " answer || true
      writeDisplayLog "    Own stack (1) or the existing one (2)? Answer: ${answer:-none}"
      if [[ "$answer" == "2" ]]; then
        detail "Using the existing stack '$stackName'."
      else
        stackName="$ownStackName"
        namePrefix="$defaultNamePrefix-$macSuffix"
        readStackStatus "$stackName" || die "AWS would not show the stack '$stackName' in $awsRegion. Nothing was created."
      fi
    fi
  fi
fi
detail "Stack name:  $stackName"

licenseKey="$(envValue FLEET_LICENSE_KEY)"
if [[ -z "$licenseKey" ]]; then
  say "Note: FLEET_LICENSE_KEY is empty, so this is Fleet Free. The S3 installer settings and custom packages are Fleet Premium features; they stay unused until a licence or trial key is in .env."
fi

# ---------------------------------------------------------------- check ---
if [[ "$checkOnly" == "yes" ]]; then
  detail "Stack status: ${currentStatus:-not deployed}"
  if [[ -n "$currentStatus" ]]; then
    for outputKey in FleetServerBucketName FleetServerUserName AutopkgBucketName AutopkgCloudFrontDomain AutopkgCloudFrontDistributionId AutopkgUserName; do
      detail "  $outputKey: $(stackOutput "$outputKey")"
    done
  fi
  envBucket="$(envValue FLEET_S3_SOFTWARE_INSTALLERS_BUCKET)"
  detail ".env bucket setting:        ${envBucket:-not set}"
  if [[ -n "$(envValue FLEET_S3_SOFTWARE_INSTALLERS_SECRET_ACCESS_KEY)" ]]; then
    detail ".env access key:            set"
  else
    detail ".env access key:            not set"
  fi
  detail "fleetlab.sh passthrough:    $(python3 "$patchTool" "$labDir" --check 2>&1 || true)"
  runningBucket="$(containerEnv FLEET_S3_SOFTWARE_INSTALLERS_BUCKET)"
  detail "Fleet container sees bucket: ${runningBucket:-no}"
  exit 0
fi

# ---------------------------------------------------------------- stack ---
say "CloudFormation stack"
if [[ -z "$currentStatus" ]]; then
  say "This creates in AWS account $accountId, region $awsRegion:"
  detail "- a private S3 bucket for Fleet's software installers and an IAM user for Fleet"
  if [[ "$createStaging" != "false" ]]; then
    detail "- a private S3 bucket behind a CloudFront distribution for AutoPkg, and an IAM user for AutoPkg"
  fi
  read -r -p "Create stack '$stackName'? [y/N] " answer
  [[ "$answer" =~ ^[Yy]$ ]] || die "Cancelled. Nothing was created."
else
  detail "Stack exists (status $currentStatus). Applying the template again only changes what differs."
fi

deployArgs=(cloudformation deploy --stack-name "$stackName" --template-file "$templateFile"
  --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset
  --tags project=fleet-lab)
parameterOverrides=""
if [[ -n "$createStaging" ]]; then
  parameterOverrides="CreateAutopkgStaging=$createStaging"
fi
if [[ "$namePrefix" != "$defaultNamePrefix" ]]; then
  parameterOverrides="$parameterOverrides NamePrefix=$namePrefix"
fi
if [[ -n "${parameterOverrides# }" ]]; then
  # Unquoted on purpose: one word per parameter.
  # shellcheck disable=SC2206
  deployArgs+=(--parameter-overrides $parameterOverrides)
fi
say "Deploying. A new CloudFront distribution takes 3 to 10 minutes."
if ! awsCmd "${deployArgs[@]}" 2>&1 | tee -a "$logFile"; then
  die "The stack did not deploy. See the Events tab of '$stackName' in the CloudFormation console ($awsRegion)."
fi
currentStatus="$(stackStatus)"
case "$currentStatus" in
  CREATE_COMPLETE|UPDATE_COMPLETE) ok "Stack status: $currentStatus" ;;
  *) die "Stack status is '$currentStatus'. See the Events tab of '$stackName' in the CloudFormation console." ;;
esac

# -------------------------------------------------------------- outputs ---
say "Stack outputs"
serverBucket="$(stackOutput FleetServerBucketName)"
serverUser="$(stackOutput FleetServerUserName)"
stagingBucket="$(stackOutput AutopkgBucketName)"
stagingDomain="$(stackOutput AutopkgCloudFrontDomain)"
stagingDistribution="$(stackOutput AutopkgCloudFrontDistributionId)"
stagingUser="$(stackOutput AutopkgUserName)"
[[ -n "$serverBucket" && "$serverBucket" != "None" ]] || die "The stack has no Fleet server bucket (CreateFleetServerBucket is false). Nothing to configure in Fleet."

{
  echo "generated:              $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "awsAccount:             $accountId"
  echo "awsRegion:              $awsRegion"
  echo "stackName:              $stackName"
  echo "namePrefix:             $namePrefix"
  echo "fleetServerBucket:      $serverBucket"
  echo "fleetServerUser:        $serverUser"
  echo "autopkgBucket:          ${stagingBucket:-none}"
  echo "autopkgCloudFrontDomain: ${stagingDomain:-none}"
  echo "autopkgDistributionId:  ${stagingDistribution:-none}"
  echo "autopkgUser:            ${stagingUser:-none}"
} > "$stateFile"
detail "Fleet server bucket: $serverBucket"
detail "AutoPkg bucket:      ${stagingBucket:-none}"
detail "CloudFront domain:   ${stagingDomain:-none}"
detail "State written to $stateFile"

# ------------------------------------------------------------ IAM users ---
# CloudFormation takes what it created to be still there. An IAM user that was
# deleted in the console leaves the stack "complete" and broken, and applying
# the template again changes nothing.
userIsMissing() {
  local awsAnswer
  awsAnswer="$(awsCmd iam get-user --user-name "$1" 2>&1)" && return 1
  grep -q 'NoSuchEntity' <<< "$awsAnswer"
}

usableName() {
  [[ -n "$1" && "$1" != "None" && "$1" != "none" ]]
}

# Deletes the stack and both buckets so that the stack can be created again.
# The buckets have fixed names and outlive the stack, so they have to go too.
rebuildStack() {
  local userName keyId bucketName
  for userName in "$serverUser" "$stagingUser"; do
    usableName "$userName" || continue
    for keyId in $(awsCmd iam list-access-keys --user-name "$userName" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null || true); do
      [[ "$keyId" == "None" ]] || awsCmd iam delete-access-key --user-name "$userName" --access-key-id "$keyId" >> "$logFile" 2>&1 || true
    done
  done
  say "Deleting stack '$stackName'. CloudFront makes this take several minutes."
  awsCmd cloudformation delete-stack --stack-name "$stackName" >> "$logFile" 2>&1 \
    || die "AWS would not delete the stack '$stackName'. The reason is in $logFile."
  awsCmd cloudformation wait stack-delete-complete --stack-name "$stackName" >> "$logFile" 2>&1 \
    || die "The stack '$stackName' did not finish deleting. Look at its Events tab in the CloudFormation console ($awsRegion), then re-run."
  for bucketName in "$serverBucket" "$stagingBucket"; do
    usableName "$bucketName" || continue
    if awsCmd s3api head-bucket --bucket "$bucketName" >/dev/null 2>&1; then
      awsCmd s3 rb "s3://$bucketName" --force >> "$logFile" 2>&1 \
        || die "Could not delete bucket $bucketName. The reason is in $logFile."
      detail "Bucket $bucketName emptied and deleted"
    fi
  done
  ok "Stack '$stackName' and its buckets are gone"
}

missingUsers=""
for userName in "$serverUser" "$stagingUser"; do
  usableName "$userName" || continue
  if userIsMissing "$userName"; then missingUsers="$missingUsers $userName"; fi
done
if [[ -n "$missingUsers" ]]; then
  warn "The stack '$stackName' lists an IAM user that AWS no longer has:$missingUsers"
  detail "The user was deleted outside CloudFormation, and the stack cannot put it back by itself."
  detail "Rebuilding fixes it: the stack and both buckets are deleted, with every installer in them,"
  detail "and this script then creates all of it again."
  answer=""
  read -r -p "Rebuild stack '$stackName' now? [y/N] " answer || true
  writeDisplayLog "    Rebuild the stack? Answer: ${answer:-none}"
  [[ "$answer" =~ ^[Yy]$ ]] || die "The stack was left as it is. It cannot serve this lab until its IAM users exist again."
  rebuildStack
  say "Starting over to create the stack again"
  exec "$0" ${originalArgs[@]+"${originalArgs[@]}"}
fi

# ----------------------------------------------------------- access key ---
say "Access key for the Fleet server"
envChanged=no
existingKeyId="$(envValue FLEET_S3_SOFTWARE_INSTALLERS_ACCESS_KEY_ID)"
activeKeyIds="$(awsCmd iam list-access-keys --user-name "$serverUser" \
  --query 'AccessKeyMetadata[?Status==`Active`].AccessKeyId' --output text 2>/dev/null || true)"
allKeyCount="$(awsCmd iam list-access-keys --user-name "$serverUser" \
  --query 'length(AccessKeyMetadata)' --output text 2>/dev/null || echo 0)"

if [[ -n "$existingKeyId" && -n "$(envValue FLEET_S3_SOFTWARE_INSTALLERS_SECRET_ACCESS_KEY)" ]] \
   && grep -qw "$existingKeyId" <<< "$activeKeyIds"; then
  ok "The key in .env (ending ${existingKeyId: -4}) is active. Keeping it."
else
  if [[ "$allKeyCount" -ge 2 ]]; then
    # Two keys is the AWS maximum, and this lab's .env holds neither of them as
    # an active key. They are left over from earlier builds.
    oldestKey="$(awsCmd iam list-access-keys --user-name "$serverUser" \
      --query 'AccessKeyMetadata[].[CreateDate,AccessKeyId]' --output text 2>/dev/null | sort | head -1 || true)"
    oldestKeyId="$(awk '{print $2}' <<< "$oldestKey")"
    [[ -n "$oldestKeyId" ]] || die "IAM user $serverUser already has two access keys, the AWS maximum. Delete one in the IAM console (Users > $serverUser > Security credentials), then re-run."
    warn "IAM user $serverUser already has two access keys, the AWS maximum, and this lab's .env uses neither."
    detail "They are left over from earlier builds of a lab on this stack. One has to go before a new key can be created."
    detail "If a lab on another Mac uses this stack, it may be running on one of them."
    answer=""
    read -r -p "Delete the older key (ending ${oldestKeyId: -4}, created $(awk '{print $1}' <<< "$oldestKey"))? [y/N] " answer || true
    writeDisplayLog "    Delete the older access key? Answer: ${answer:-none}"
    [[ "$answer" =~ ^[Yy]$ ]] || die "No key was deleted. Delete one in the IAM console (Users > $serverUser > Security credentials), then re-run."
    awsCmd iam delete-access-key --user-name "$serverUser" --access-key-id "$oldestKeyId" >> "$logFile" 2>&1 \
      || die "Could not delete access key ending ${oldestKeyId: -4}. The reason is in $logFile."
    ok "Deleted the access key ending ${oldestKeyId: -4}"
  fi
  cp "$labDir/.env" "$labDir/.env.bak-$timeStamp"
  chmod 600 "$labDir/.env.bak-$timeStamp"
  newKey="$(awsCmd iam create-access-key --user-name "$serverUser" \
    --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text)"
  newKeyId="$(awk '{print $1}' <<< "$newKey")"
  newKeySecret="$(awk '{print $2}' <<< "$newKey")"
  unset newKey
  [[ -n "$newKeyId" && -n "$newKeySecret" ]] || die "AWS did not return an access key."
  setEnvValue FLEET_S3_SOFTWARE_INSTALLERS_ACCESS_KEY_ID "$newKeyId"
  setEnvValue FLEET_S3_SOFTWARE_INSTALLERS_SECRET_ACCESS_KEY "$newKeySecret"
  unset newKeySecret
  envChanged=yes
  ok "New access key (ending ${newKeyId: -4}) written to .env. Previous .env saved as .env.bak-$timeStamp"
fi

if [[ "$(envValue FLEET_S3_SOFTWARE_INSTALLERS_BUCKET)" != "$serverBucket" ]]; then
  setEnvValue FLEET_S3_SOFTWARE_INSTALLERS_BUCKET "$serverBucket"
  envChanged=yes
fi
if [[ "$(envValue FLEET_S3_SOFTWARE_INSTALLERS_REGION)" != "$awsRegion" ]]; then
  setEnvValue FLEET_S3_SOFTWARE_INSTALLERS_REGION "$awsRegion"
  envChanged=yes
fi
chmod 600 "$labDir/.env"
ok "FLEET_S3_SOFTWARE_INSTALLERS_BUCKET and _REGION are set in .env"

# ---------------------------------------------------------------- patch ---
say "fleetlab.sh passthrough"
patchResult="$(python3 "$patchTool" "$labDir" 2>&1)" || die "Could not patch fleetlab.sh: $patchResult"
ok "fleetlab.sh: $patchResult"
bash -n "$labDir/fleetlab.sh" || die "fleetlab.sh no longer parses after the patch. Restore the backup next to it."

# ------------------------------------------------------------- recreate ---
say "Recreate the Fleet container"
runningBucket="$(containerEnv FLEET_S3_SOFTWARE_INSTALLERS_BUCKET)"
runningKeyId="$(containerEnv FLEET_S3_SOFTWARE_INSTALLERS_ACCESS_KEY_ID)"
if [[ "$envChanged" == "no" && "$runningBucket" == "$serverBucket" \
      && "$runningKeyId" == "$(envValue FLEET_S3_SOFTWARE_INSTALLERS_ACCESS_KEY_ID)" ]]; then
  ok "The running container already has these settings. Not recreating it."
else
  say "Running 04-update-fleet.sh --force (database backup, then recreate)"
  "$projectDir/scripts/04-update-fleet.sh" --force
fi

# --------------------------------------------------------------- verify ---
say "Verify"
runningBucket="$(containerEnv FLEET_S3_SOFTWARE_INSTALLERS_BUCKET)"
[[ "$runningBucket" == "$serverBucket" ]] \
  || die "The Fleet container does not have FLEET_S3_SOFTWARE_INSTALLERS_BUCKET=$serverBucket (it has '${runningBucket:-nothing}'). Check that fleetlab.sh is patched: $0 --check"
ok "Fleet container has the bucket setting"

# New IAM keys take a few seconds to work everywhere.
keyWorks=no
for _ in $(seq 1 10); do
  if env -u AWS_PROFILE -u AWS_SESSION_TOKEN \
       AWS_ACCESS_KEY_ID="$(envValue FLEET_S3_SOFTWARE_INSTALLERS_ACCESS_KEY_ID)" \
       AWS_SECRET_ACCESS_KEY="$(envValue FLEET_S3_SOFTWARE_INSTALLERS_SECRET_ACCESS_KEY)" \
       aws --region "$awsRegion" s3api list-objects-v2 --bucket "$serverBucket" --max-keys 1 >/dev/null 2>&1; then
    keyWorks=yes
    break
  fi
  sleep 3
done
if [[ "$keyWorks" == "yes" ]]; then
  ok "The Fleet server key can list the bucket"
else
  problem "The Fleet server key could not list $serverBucket. Wait a minute and run: $0 --check"
fi

if [[ -z "$licenseKey" ]]; then
  say "Note: Fleet Free does not use the bucket. Add a Fleet Premium or trial key as FLEET_LICENSE_KEY in $labDir/.env, then run: $projectDir/scripts/04-update-fleet.sh --force"
fi
say "Done. Next: $projectDir/scripts/06-autopkg-fleet.sh"

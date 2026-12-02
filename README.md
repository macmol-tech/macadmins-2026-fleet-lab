# Fleet lab scripts

Six scripts that build a Fleet lab on an Apple silicon Mac: Fleet in Apple container, a named Cloudflare Tunnel in front of it, S3 storage for software installers, and AutoPkg with FleetImporter. A seventh takes the lab off the Mac again.

All of it has run on a Mac, from an empty machine to a working lab.

## What is in the repository

| Path | What it is |
|---|---|
| `scripts/01-deploy-fleet-lab.sh` | Deploys Fleet with `fleetlab.sh`. On a Mac that already has a lab it only updates it; `--reset` wipes it |
| `scripts/02-cloudflare-tunnel.sh` | Asks once for the lab's public hostname, creates the named tunnel, its config, the DNS record and a launch agent, then waits for the public address |
| `scripts/03-verify.sh` | Changes nothing. Eight checks, each with an ` ok` or `error:` line |
| `scripts/04-update-fleet.sh` | Dumps the database, then updates Fleet. Records each update, failed ones included, in `logs/update-history.txt` |
| `scripts/05-aws-s3-storage.sh` | Deploys the CloudFormation stack, writes the S3 settings into `.env`, patches `fleetlab.sh`, recreates the Fleet container. Gives a second Mac in the same AWS account its own stack |
| `scripts/06-autopkg-fleet.sh` | Sets up AutoPkg with FleetImporter, in direct or GitOps mode, and checks the GitOps repository |
| `scripts/99-remove-lab.sh` | Takes the lab off this Mac. With options also the AWS storage and the installed tools. See "Removing the lab" |
| `scripts/lib/display.sh` | How the scripts print. The same `==>`, ` ok` and `error:` lines as `fleetlab.sh` |
| `scripts/lib/settings.sh` | Where the scripts find the public hostname and the tunnel name, and how they turn this Mac's name into part of a tunnel or stack name |
| `tools/patchFleetlabS3.py` | Used by script 05. Makes `fleetlab.sh` pass `FLEET_S3_*` settings to the Fleet container |
| `aws/fleet-lab-s3.yaml` | Used by script 05. Both buckets, CloudFront and the two IAM users |
| `examples/cloudflared-config.example.yml` | What the tunnel config looks like once script 02 has written it. For reading only |

The repository holds no secrets, and the scripts are written to keep them out of their logs.

What the scripts write while they run stays on your Mac: `logs/` and `cloudflared/` (a copy of your tunnel config) are in `.gitignore`, because they carry your hostname, tunnel ID and AWS account number.

## Where to put it

Anywhere. Clone the repository or unpack a download; every script works out its own folder and keeps its logs in `logs/` next to `scripts/`.

The lab itself (`fleetlab.sh`, `.env`, `certs/`) goes to `~/fleet-lab`, outside this folder.

## What you need

- An Apple silicon Mac on macOS 26 or later, with an administrator account and Homebrew
- A domain whose nameservers are at Cloudflare
- For script 05: an AWS account. For custom packages in Fleet: a Fleet Premium or trial key
- For script 06 in GitOps mode: a Fleet GitOps repository on GitHub. The script signs you in with the GitHub CLI and can use that login as the token, so a separate token is optional

The scripts install what is missing: cloudflared, the AWS CLI, the GitHub CLI and Node.js for fleetctl through Homebrew, and AutoPkg from its GitHub releases after asking. Homebrew has no cask for AutoPkg. Script 06 installs AutoPkg 2.9.0, the version this lab ran on. `AUTOPKG_VERSION=latest` installs the newest release instead, which is 3.0.0 at the time of writing and checks recipes more strictly.

## Settings

You set one thing, the public hostname of your lab. Script 02 asks for it on its first run, for example `fleet.example.com`, and saves it to `logs/tunnel-state.txt`. Scripts 03, 04 and 06 read it from there, so nobody asks twice.

The tunnel is called `fleet-lab`. If your Cloudflare account already has a tunnel of that name and its credentials file is not on this Mac, it belongs to another Mac. The script leaves it alone and creates `fleet-lab-<name of this Mac>`. It never deletes a tunnel.

Environment variables override what is saved:

| Variable | Without it | Read by |
|---|---|---|
| `PUBLIC_HOSTNAME` | asked once by script 02, then saved | 02, 03, 04, 06 |
| `TUNNEL_NAME` | `fleet-lab`, or the name script 02 saved | 02, 03 |
| `FLEET_LAB_DIR` | `~/fleet-lab` | 01 to 05, 99 |
| `FLEET_PORT` | `1337` | 02, 03 |
| `STACK_NAME` | `fleet-lab-s3`, or the name script 05 saved | 05, 99 |
| `AWS_PROFILE` | none | 05, 06, 99 |
| `RECIPE_ID` | `com.github.fleet.GoogleChrome` | 06, 99 |
| `AUTOPKG_VERSION` | `2.9.0`, only used when AutoPkg is missing | 06 |

The launch agent is always called `tech.macmol.fleetlab.tunnel` (written by 02, checked by 03, removed by 99).

Script 05 picks the AWS region in this order: `--region`, the region it saved in `logs/s3-state.txt`, `AWS_REGION` or `AWS_DEFAULT_REGION`, the region in your AWS CLI configuration, then `eu-central-1`. If your AWS organization denies CloudFormation in that region, the script says so and asks for another one. Nothing is created before that.

Two labs in one Cloudflare account need two hostnames. If the hostname you enter already has a DNS record, script 02 asks before it replaces it, because the record may be serving the other lab.

Two labs in one AWS account need two stacks. Fleet removes installers from its bucket that its own database does not list, so two Fleet servers should not share a bucket. When script 05 finds a stack `fleet-lab-s3` that this lab did not create, it offers this Mac its own stack, `fleet-lab-<name of this Mac>-s3`, with its own buckets and IAM users. Answer `2` there only when this Mac is rebuilding the lab that created the existing stack and `logs/s3-state.txt` got lost.

## Building from zero

Run these from the repository folder.

1. `scripts/01-deploy-fleet-lab.sh`. It asks `Delete ALL Fleet data` even when there is no lab yet. Answer `y`. It may also ask for your admin password.
2. `scripts/02-cloudflare-tunnel.sh`. It asks for the public hostname, then your browser opens for the Cloudflare login. If the hostname still has a DNS record from an earlier tunnel, the script asks before it replaces it.
3. `scripts/03-verify.sh`.
4. In the browser, open the public address, create the admin account and set the Fleet server URL to the public address. Then:

   ```sh
   fleetctl config set --address https://fleet.example.com
   fleetctl login
   ```

5. Put the licence key into `~/fleet-lab/.env` as `FLEET_LICENSE_KEY`, then run `scripts/05-aws-s3-storage.sh`. If `aws login` asks for a region, enter the one your storage should live in. On its first run the script recreates the Fleet container, which also loads the key.
6. In Fleet, turn on Apple MDM. Create the two API-only users (maintainer for AutoPkg, gitops for the workflow) and give the GitOps repository its two secrets, `FLEET_URL` and `FLEET_API_TOKEN`.
7. `scripts/06-autopkg-fleet.sh --gitops --repo-url https://github.com/OWNER/REPO.git`. It signs you in to GitHub with `gh auth login` if needed, asks whether that login should be AutoPkg's GitHub token, and offers to set `FLEET_URL` or `FLEET_API_TOKEN` in the repository when one is missing. At its end the script offers to run the recipe for you. To run it yourself, do it from your home folder and by name. A path into the `fleet-recipes` folder runs the repository's own recipe, which is fixed to direct mode:

   ```sh
   cd ~
   autopkg run -v GoogleChrome.fleet.recipe.yaml
   ```

Script 04 is for later, when a new Fleet release is out. Use it in place of `./fleetlab.sh update`, because it dumps the database first.

After script 01 with `--reset`, run script 05 again. The fresh `fleetlab.sh` and `.env` no longer carry the S3 settings.

## Removing the lab

`scripts/99-remove-lab.sh --check` lists what it would remove and changes nothing. Start with that.

Without options the script removes the lab from this Mac, after one question:

- the tunnel's launch agent and its logs
- this Mac's Cloudflare tunnel, its config and its credentials file. A tunnel whose credentials file is not on this Mac belongs to another Mac and stays.
- the Fleet containers, their five data volumes and the lab network
- the access key this lab used for its S3 bucket
- `~/fleet-lab`

The data volumes are deleted for good, and with them the Fleet database. Files are moved to `~/fleet-lab.old-<timestamp>` and not deleted, so the licence key in `.env` and the database dumps stay within reach. Remove that folder yourself when you need nothing from it. It holds secrets.

The hostname, the tunnel name and the AWS region stay saved in `logs/`, so the next build asks for nothing twice.

| Option | Adds |
|---|---|
| `--aws` | Deletes the AWS storage: the access keys of both IAM users, the stack and both buckets with their contents. Asks again and wants the stack name typed. A lab on another Mac that uses the same stack loses its storage too |
| `--tools` | Offers to uninstall fleetctl, the lab's AutoPkg settings, AutoPkg, cloudflared, the GitHub CLI, the AWS CLI, Node.js and Apple container. One question each, because other work on the Mac may need them |
| `--all` | Both of the above, plus the Cloudflare login (`cert.pem`) and the settings saved in `logs/` |
| `--check` | Reports only |
| `--region NAME`, `--profile NAME` | As in script 05 |

The script cannot remove the DNS record of the public hostname, because cloudflared has no command for that. The record stays and points at nothing until script 02 replaces it, which it asks about. Rules in the Cloudflare dashboard, the GitOps repository, the push certificate at Apple, Rosetta and Homebrew also stay.

## Options

| Script | Options |
|---|---|
| 01 | `--reset` wipes the existing lab and deploys a clean one |
| 02 | `--hostname NAME` sets the public hostname without the question, `--overwrite-dns` replaces an existing DNS record without asking |
| 03 | none |
| 04 | `--check` only reports versions, `--force` updates even when the versions match, `--pin` pins `FLEET_IMAGE` to the new version |
| 05 | `--check` only reports, `--region NAME`, `--profile NAME`, `--no-staging` skips the AutoPkg bucket and CloudFront |
| 06 | `--gitops`, `--repo-url URL`, `--check`, `--team-id N`, `--all-parents`, `--new-tokens`, `--profile NAME` |
| 99 | `--check`, `--aws`, `--tools`, `--all`, `--region NAME`, `--profile NAME` |

Pass `--gitops` every time you run script 06 in GitOps mode. Without it the script sets the Chrome override back to direct mode. Direct mode cannot upload Google Chrome: the package is about 360 MB, uploads pass through Cloudflare, and its Free plan cuts request bodies over 100 MB. `autopkg run` then stops with `urlopen error EOF occurred in violation of protocol`. Script 06 says so at its end and does not offer the run command in that case.

All seven are safe to run again.

## Licence

MIT, see `LICENSE`. You can use and change the scripts for anything. They come without warranty.

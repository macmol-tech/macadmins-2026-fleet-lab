# Fleet lab scripts

[![License: MIT](https://img.shields.io/github/license/macmol-tech/macadmins-2026-fleet-lab?color=green)](https://github.com/macmol-tech/macadmins-2026-fleet-lab?tab=MIT-1-ov-file#)
[![Platform: macOS](https://img.shields.io/badge/platform-macOS-lightgrey)](#)
[![minOS](https://img.shields.io/badge/macOS-26.0%2B-success)](#)
[![Architecture](https://img.shields.io/badge/arch-Apple%20silicon-blue)](#)
[![Fleet](https://img.shields.io/badge/Fleet-4.96%20%7C%205.0-blueviolet)](https://fleetdm.com)
[![Shell](https://img.shields.io/badge/shell-bash-green)](#)
[![Guide](https://img.shields.io/badge/guide-macmol.tech-red)](https://macmol.tech/blog/en/fleet-lab-from-zero/)

**Seven scripts that build a [Fleet](https://fleetdm.com) lab on an Apple silicon Mac and take it off again: Fleet in Apple container, a Cloudflare Tunnel in front of it, S3 storage for software installers, and AutoPkg that opens pull requests in a GitOps repository.**

The full walkthrough, with screenshots, the real output and the things that went wrong, is on the blog:

- English: [A Fleet lab from zero: one clone, seven scripts](https://macmol.tech/blog/en/fleet-lab-from-zero/)
- Polski: [Lab Fleeta od zera: jeden clone, siedem skryptów](https://macmol.tech/blog/pl/fleet-lab-from-zero/)

This README is the short version.

---

## Intended use

A lab for learning and testing Fleet, MDM and GitOps on hardware you own. The scripts were written for one Mac at home.

> [!WARNING]
> **This is a lab and not a production deployment.**
> Fleet's login page ends up on the public internet. Use a long admin password that you use nowhere else.

## Requirements

- An Apple silicon Mac on macOS 26 or later, with an administrator account
- [Homebrew](https://brew.sh) and the Xcode Command Line Tools
- A domain whose nameservers are at Cloudflare. The free plan is enough
- For script 05: an AWS account
- For fleets, GitOps and custom packages: a Fleet Premium or trial key
- For script 06 in GitOps mode: a Fleet GitOps repository on GitHub

The scripts install the rest after asking: Apple container, cloudflared, fleetctl with Node.js, the AWS CLI, the GitHub CLI and AutoPkg.

## Quick start

```sh
git clone https://github.com/macmol-tech/macadmins-2026-fleet-lab.git
cd macadmins-2026-fleet-lab
scripts/01-deploy-fleet-lab.sh
scripts/02-cloudflare-tunnel.sh
scripts/03-verify.sh
```

Script 02 asks once for the lab's public hostname, for example `fleet.example.com`. After script 03, open that address, create the admin account and keep the public address as the Fleet URL. The lab itself lives in `~/fleet-lab`, outside this folder.

The remaining steps need a few minutes in Fleet, at Apple and on GitHub between the scripts. The [guide](https://macmol.tech/blog/en/fleet-lab-from-zero/) has them in order:

1. Put the licence key into `~/fleet-lab/.env` as `FLEET_LICENSE_KEY`.
2. Create two API-only users with `fleetctl`: `autopkg` (maintainer) and `gitops` (gitops).
3. Turn on Apple MDM in Fleet.
4. `scripts/05-aws-s3-storage.sh`
5. Give the GitOps repository its secrets, `FLEET_URL` and `FLEET_API_TOKEN`.
6. `scripts/06-autopkg-fleet.sh --gitops --repo-url https://github.com/OWNER/REPO.git`

## Scripts

| Script | What it does | Options |
|---|---|---|
| `01-deploy-fleet-lab.sh` | Installs Apple container if needed and deploys Fleet with Fleet's `fleetlab.sh`. On a Mac that already has a lab it only updates it | `--major` crosses a major release, `--reset` wipes the lab and deploys a clean one |
| `02-cloudflare-tunnel.sh` | Creates the tunnel, its config, the DNS record and a launch agent, then waits for the public address | `--hostname NAME`, `--overwrite-dns` |
| `03-verify.sh` | Eight checks from the inside and the outside. Changes nothing | none |
| `04-update-fleet.sh` | Dumps the database, then updates Fleet within its major line | `--check`, `--force`, `--pin`, `--major` |
| `05-aws-s3-storage.sh` | Deploys the CloudFormation stack in `aws/`, connects Fleet to its bucket and recreates the container | `--check`, `--region NAME`, `--profile NAME`, `--no-staging` |
| `06-autopkg-fleet.sh` | Sets up AutoPkg with FleetImporter and checks the GitOps repository | `--gitops`, `--repo-url URL`, `--check`, `--fleet-id N`, `--all-parents`, `--new-tokens`, `--profile NAME` |
| `99-remove-lab.sh` | Takes the lab off this Mac | `--check`, `--aws`, `--tools`, `--all`, `--region NAME`, `--profile NAME` |

Every script is safe to run again, writes a log to `logs/` and explains its options in the comment at its top. `scripts/lib/` holds what they share, `tools/patchFleetlabS3.py` is used by script 05, and `examples/` shows a finished tunnel config.

> [!IMPORTANT]
> Pass `--gitops` every time you run script 06 in GitOps mode. Without it the script sets the recipe override back to direct mode.

## Fleet 5

Fleet 5 is a major release. It renames teams to fleets across the REST API, the GitOps YAML and `fleetctl`, and the image tag `latest` now points at it. Fleet's [upgrade guide](https://fleetdm.com/guides/upgrade-to-fleet-5) lists every change. What that means for this lab:

- **A new lab** starts on Fleet 5. Nothing to do.
- **A lab on Fleet 4** stays on Fleet 4 until you say otherwise. Scripts 01 and 04 update it to the newest Fleet 4 release and pin `FLEET_IMAGE` there, so that neither `./fleetlab.sh update` nor script 05 pulls Fleet 5 by accident.
- **To upgrade**, read the guide, then run `scripts/04-update-fleet.sh --major` (or `01 --major`). The script goes to the newest Fleet 4 first, then to Fleet 5, with a database dump before each step, and asks once before it starts. Run script 01 afterwards so that `fleetctl` matches the server: `fleetctl` 4 does not work against Fleet 5.
- **GitOps repository**: rename the Fleet 4 keys before you upgrade (`team_settings` to `settings`, `macos_settings` to `apple_settings`, `custom_settings` to `configuration_profiles`, `macos_setup` to `setup_experience`, `no-team.yml` to `unassigned.yml`) and move the workflow to `fleetctl` 5. Script 06 checks the fleet file for the old names.
- **AutoPkg, direct mode**: at the time of writing, FleetImporter in fleet-recipes still sends `team_id`, which Fleet 5 refuses. Script 06 detects this and points you to GitOps mode, which does not go through the Fleet API and keeps working.

Going back to Fleet 4 means restoring the dump from `~/fleet-lab/backups/`. Fleet 4 cannot read the settings Fleet 5 renames.

## Settings

The public hostname is the only setting you have to give. Script 02 saves it to `logs/tunnel-state.txt` and the other scripts read it there. Environment variables override what is saved:

| Variable | Default |
|---|---|
| `PUBLIC_HOSTNAME` | Asked once by script 02 |
| `TUNNEL_NAME` | `fleet-lab` |
| `FLEET_LAB_DIR` | `~/fleet-lab` |
| `FLEET_PORT` | `1337` |
| `STACK_NAME` | `fleet-lab-s3` |
| `AWS_PROFILE` | none |
| `RECIPE_ID` | `com.github.fleet.GoogleChrome` |
| `AUTOPKG_VERSION` | `2.9.0`, used only when AutoPkg is missing |

A second Mac in the same Cloudflare or AWS account gets its own tunnel and its own stack, named after the Mac. The scripts never reuse or delete what another Mac created. Two labs still need two hostnames.

## Removing the lab

```sh
scripts/99-remove-lab.sh --check
scripts/99-remove-lab.sh
```

`--check` lists what would go. Without options the script removes the tunnel, the containers with their data and the lab's S3 access key, after one question. It moves `~/fleet-lab` to `~/fleet-lab.old-<timestamp>`, so `.env` and the database dumps stay within reach. That folder holds secrets, so delete it yourself when you are done with it.

> [!CAUTION]
> The data volumes are deleted for good, and with them the Fleet database. `--aws` also deletes the stack and both buckets with their contents.

`--tools` offers to uninstall what the scripts installed, one question per tool. `--all` does both and also removes the Cloudflare login and the saved settings.

## Limitations

- Tested on one MacBook Pro and one Mac Studio, macOS 27, Fleet 4.94 to 4.96. The Fleet 5 upgrade path follows Fleet's guide and has not yet been run end to end on these Macs. Other setups may behave differently.
- The Fleet image is built for Intel and runs under Rosetta.
- In direct mode, uploads pass through Cloudflare, and its Free plan cuts request bodies over 100 MB. Use `--gitops` for larger packages such as Google Chrome.
- `99-remove-lab.sh` cannot delete the DNS record of the public hostname, because cloudflared has no command for that. Script 02 offers to replace it on the next build.
- The GitOps repository, the push certificate at Apple and rules in the Cloudflare dashboard are yours to clean up.

## Troubleshooting

Run `scripts/03-verify.sh` first. The first line that starts with `error:` names the part that is down: a container, Fleet, the tunnel or Cloudflare.

| Symptom | Cause and fix |
|---|---|
| `curl: (56) ... 403` while a script looks up a release | GitHub's limit of 60 anonymous API requests an hour. The scripts fall back to the release page. If you still see it, wait an hour |
| Cloudflare "Error 1033" right after script 02 | The DNS record has just moved to a new tunnel. Wait a minute or two |
| `403` in "public healthz as a Python client" | Cloudflare's Browser Integrity Check. Switch it off for the lab's hostname with a configuration rule |
| `forbidden` in a GitOps dry run | `FLEET_API_TOKEN` holds the token of a user without the gitops role |
| GitOps apply fails with `could not download software package` | A package definition points at an address that no longer exists. A dry run does not catch this |
| S3 settings are gone after `01 --reset` | Run script 05 again |
| `fleetctl` stops with a version error | `fleetctl` and the server are on different major lines. Run script 01, which installs the matching one |
| FleetImporter fails with `422` or `410` in direct mode | The lab runs Fleet 5 and FleetImporter still uses the Fleet 4 API. Use `--gitops`, or update fleet-recipes once it supports Fleet 5 |
| GitOps dry run fails with `unknown key` after the upgrade | The repository still has Fleet 4 key names. See the Fleet 5 section above |
| Script 04 says "This run stays on Fleet 4" | A new major release is out. Read the Fleet 5 section, then use `--major` |

Each script's log in `logs/` has the full output of its last runs.

## Security

The repository holds no secrets, and the scripts keep keys and tokens out of their output and logs. `logs/` and `cloudflared/` are in `.gitignore` because they carry your hostname, tunnel ID and AWS account number.

> [!TIP]
> Back up `~/fleet-lab/.env`. It holds the server's private key, and Fleet's database cannot be read without it.

## Support

Open an [issue](https://github.com/macmol-tech/macadmins-2026-fleet-lab/issues) and include the macOS version, the script and its options, and the relevant lines of its log. Check the log for your hostname and account number before you paste it.

## Contributing

Pull requests are welcome. Keep the style of the existing scripts: `bash`, camelCase names, output through `scripts/lib/display.sh`, and a script that can run twice without harm.

## Credits

Written by Łukasz Molenda, [macmol.tech](https://macmol.tech), for a talk at MacAdmins Poland. The lab builds on Fleet's [fleetlab](https://fleetdm.com/guides/deploy-a-fleet-lab-with-apple-container-and-fleetlab) and on [fleet-recipes](https://github.com/autopkg/fleet-recipes) with FleetImporter.

## License

MIT, see [`LICENSE`](LICENSE). The scripts come without warranty.

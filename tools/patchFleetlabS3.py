"""Make fleetlab.sh pass FLEET_S3_* settings from .env to the Fleet container.

The stock fleetlab.sh starts the Fleet container with a fixed list of settings,
so S3 settings added to .env never reach Fleet. This adds a small block to
run_fleet that forwards every exported FLEET_S3_* variable.

Usage:  python3 patchFleetlabS3.py <labDir>          apply (safe to repeat)
        python3 patchFleetlabS3.py <labDir> --check  exit 0 if patched, 1 if not

Script 01 downloads a fresh fleetlab.sh, which removes the patch. Script 05
applies it again.
"""
import shutil
import sys
import time

marker = "# fleetlab-s3-passthrough"
runAnchor = "  container run -d --name fleet --network \"$NET\" \\\n"
imageAnchor = "    \"$FLEET_IMAGE\" sh -c \"/usr/bin/fleet prepare db --no-prompt && /usr/bin/fleet serve\" >/dev/null\n"

collectBlock = (
    "  " + marker + ": forward FLEET_S3_* settings from .env to the Fleet container\n"
    "  local s3Name\n"
    "  local -a s3Args=()\n"
    "  while IFS= read -r s3Name; do\n"
    "    if [[ -n \"$s3Name\" ]]; then s3Args+=(-e \"${s3Name}=${!s3Name}\"); fi\n"
    "  done < <(compgen -e | grep '^FLEET_S3_' || true)\n"
    "\n"
)
argsLine = "    ${s3Args[@]+\"${s3Args[@]}\"} \\\n"


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    labDir = sys.argv[1].rstrip("/")
    checkOnly = "--check" in sys.argv[2:]
    scriptPath = labDir + "/fleetlab.sh"
    with open(scriptPath) as handle:
        source = handle.read()

    if marker in source:
        print("already patched")
        return 0
    if checkOnly:
        print("not patched")
        return 1

    if source.count(runAnchor) != 1 or source.count(imageAnchor) != 1:
        print("fleetlab.sh does not look as expected (run_fleet has changed upstream). Not patched.")
        return 3

    backupPath = scriptPath + ".bak-" + time.strftime("%Y%m%d-%H%M%S")
    shutil.copy2(scriptPath, backupPath)
    source = source.replace(runAnchor, collectBlock + runAnchor)
    source = source.replace(imageAnchor, argsLine + imageAnchor)
    with open(scriptPath, "w") as handle:
        handle.write(source)
    print("patched (backup: " + backupPath + ")")
    return 0


if __name__ == "__main__":
    sys.exit(main())

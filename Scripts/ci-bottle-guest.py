import hashlib
import json
import re
import shlex
import subprocess
import sys
import tarfile
from pathlib import Path


def relative_file(root, path):
    relative = Path(path)
    if relative.is_absolute() or ".." in relative.parts:
        raise ValueError(f"Invalid input path: {path}")
    file = (root / relative).resolve(strict=True)
    file.relative_to(root)
    if not file.is_file():
        raise ValueError(f"Expected a regular file: {path}")
    return file


def run(miso, fixture, output, config):
    output.mkdir(mode=0o700)
    inputs = (fixture / "inputs").resolve(strict=True)
    recipe = json.loads((fixture / "recipe.json").read_bytes())
    step, = (item for item in recipe["steps"] if item["stage"] == "bottles")
    record = step["files"]["resolution"]
    resolution = relative_file(inputs, record["path"])
    raw = resolution.read_bytes()
    if resolution.name != "resolution.json" or hashlib.sha256(raw).hexdigest() != record["sha256"]:
        raise ValueError("Unexpected bottle resolution")
    bottles = (inputs / step["directories"]["bottles"]).resolve(strict=True)
    bottles.relative_to(inputs)
    options = [arg for name in step["formulae"] for arg in ("--formula", name)]
    verified = subprocess.check_output([
        str(miso), "base", "bottles", "verify", "--resolution", str(resolution.parent),
        "--bottles", str(bottles), *options
    ])
    selection = json.loads(verified)
    if selection["target"] != recipe["target"]:
        raise ValueError("Bottle target differs from the recipe")
    (output / "selection.json").write_bytes(verified)
    pin = hashlib.sha256(verified).hexdigest()
    files = {"miso": miso, "core/resolution.json": resolution}
    for item in json.loads(raw)["metadata"]:
        path = item["path"]
        files["core/" + path] = relative_file(resolution.parent, path)
    for payload in selection["payloads"]:
        for item in ("archive", "index"):
            path = payload[item]["path"]
            files["bottles/" + path] = relative_file(bottles, path)
    ssh = ["/usr/bin/ssh", "-T", "-F", str(config), "-o", "StrictHostKeyChecking=yes",
           "-o", "BatchMode=yes", "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes",
           "--", "miso-bootstrap-fixture"]
    job = subprocess.check_output([*ssh, "umask 077 && mktemp -d /private/tmp/miso-bottles.XXXXXXXX"],
                                  stdin=subprocess.DEVNULL, text=True).strip()
    if not re.fullmatch(r"/private/tmp/miso-bottles\.[a-zA-Z0-9]{8}", job):
        raise ValueError("Unexpected guest work directory")
    with subprocess.Popen([*ssh, shlex.join(["/usr/bin/tar", "-xf", "-", "-C", job])],
                          stdin=subprocess.PIPE) as upload:
        try:
            with tarfile.open(fileobj=upload.stdin, mode="w|") as archive:
                for name, file in files.items():
                    archive.add(file, arcname=name, recursive=False)
        finally:
            upload.stdin.close()
        if upload.wait():
            raise ValueError("Guest input transfer failed")
    command = [job + "/miso", "base", "bottles", "install-guest", "--resolution", job + "/core",
               "--bottles", job + "/bottles", "--selection-sha256", pin, "--output", job + "/result", *options]
    with (output / "result.json").open("xb") as result:
        installed = subprocess.run([*ssh, shlex.join(command)], stdin=subprocess.DEVNULL, stdout=result)
    for source, name in [("journal.json", "guest-journal.json"), ("runtime/journal.json", "runtime.json")]:
        read = subprocess.run([*ssh, shlex.join(["/bin/cat", job + "/result/" + source])],
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
        if not read.returncode:
            (output / name).write_bytes(read.stdout)
        elif not installed.returncode:
            read.check_returncode()
    if installed.returncode:
        with (output / "guest-logs.tar.gz").open("xb") as logs:
            subprocess.run([*ssh, shlex.join(["/usr/bin/tar", "-czf", "-", "-C", job + "/result", "logs"])],
                           stdin=subprocess.DEVNULL, stdout=logs)
        installed.check_returncode()
    receipt = json.loads((output / "result.json").read_bytes())
    verified_runtime = json.loads((output / "runtime.json").read_bytes())
    if (receipt["selectionSHA256"] != pin or receipt["target"] != recipe["target"]
            or verified_runtime["status"] != "complete" or receipt["bootSession"] != verified_runtime["result"]["bootSession"]):
        raise ValueError("Incomplete guest installation or runtime receipt")


if __name__ == "__main__":
    run(*(Path(value).resolve() for value in sys.argv[1:]))

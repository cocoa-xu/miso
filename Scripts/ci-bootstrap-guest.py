#!/usr/bin/env python3
import argparse
import fcntl
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import tarfile
import tempfile
import uuid
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def read(path):
    return json.loads(path.read_bytes())


def save(path, data):
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_bytes(data)
    temporary.replace(path)


def json_save(path, value):
    save(path, (json.dumps(value, indent=2, sort_keys=True) + "\n").encode())


def archive_ref(recipe, root):
    require(recipe["schemaVersion"] == 1, "Unsupported Base recipe")
    stages = [step for step in recipe["steps"] if step["stage"] == "bootstrap"]
    require(len(stages) == 1, "Expected one bootstrap stage")
    ref = stages[0]["files"]["archive"]
    name = Path(ref["path"])
    require(not name.is_absolute() and ".." not in name.parts and name.name == "archive.json", "Invalid bootstrap archive path")
    file = (root / name).resolve(strict=True)
    file.relative_to(root)
    require(file.stat().st_size == ref["bytes"] and digest(file) == ref["sha256"], "Bootstrap archive differs from recipe")
    return file, ref["sha256"]


def staged_receipt(path, target, archive_sha):
    record = read(path / "journal.json")
    result = record["result"]
    require(record["schemaVersion"] == 1 and record["operation"] == "stage-base-bootstrap" and record["status"] == "complete",
            "Expected the completed MISO staging journal")
    require(result["target"] == target and result["archiveSHA256"] == archive_sha and result["payloadEntries"] > 0 and
            digest(path / "bootstrap-payload.json") == result["inventorySHA256"], "Wrong staging input or inventory")
    return result


def verify_guest(journal, target, identity, staged, staging_sha):
    require(journal["schemaVersion"] == 1 and journal["operation"] == "guest-base-bootstrap" and journal["status"] == "complete",
            "Guest bootstrap did not complete; see guest-journal.json and guest-evidence.tar.gz")
    result = journal["result"]
    host = journal["host"]
    require((host["architecture"], host["productVersion"], host["productBuild"]) == ("arm64", target["version"], target["build"]),
            "Wrong guest in MISO journal")
    require(result["target"] == target and result["bootSession"] == identity["bootSession"] and
            result["stagingJournalSHA256"] == staging_sha and result["stagedPayload"] == staged and
            result["execution"] == "booted-guest" and result["prefix"] == "/opt/homebrew" and
            result["networkDenialVerified"] is True and result["baseComplete"] is False and
            result["portableRubyVersion"] == staged["portableRubyVersion"] and bool(result["homebrewVersion"]),
            "Guest journal does not match the bound guest and staged software")
    commands = {command["name"]: command["result"] for command in journal["commands"]}
    for name in ("hardware-model", "virtual-machine", "boot-session", "portable-ruby-version", "network-denial", "homebrew-version", "homebrew-prefix"):
        item = commands[name]
        require(item["exitCode"] == 0 and item["signal"] == 0 and not item["timedOut"] and not item["cancelled"], f"Unsuccessful guest check: {name}")


class Guest:
    def __init__(self, alias, config):
        require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", alias), "Expected an SSH config host alias")
        self.command = ["/usr/bin/ssh", "-T", "-F", str(config.resolve(strict=True)), "-o", "BatchMode=yes",
                        "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "ForwardAgent=no",
                        "-o", "ClearAllForwardings=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15",
                        "-o", "ServerAliveCountMax=3", "--", alias]
        self.script = Path(__file__).with_suffix(".sh").read_text()

    def run(self, *args, stdin=None, stdout=None, check=True):
        remote = shlex.join(["/usr/bin/sudo", "-n", "/bin/sh", "-c", self.script, "miso-bootstrap", *args])
        return subprocess.run(self.command + [remote], stdin=stdin if stdin is not None else subprocess.DEVNULL,
                              stdout=stdout if stdout is not None else subprocess.PIPE, check=check)

    def text(self, *args):
        return self.run(*args).stdout.decode().strip()

    def identity(self, target):
        version, build, model, virtualized, boot, system, data = self.text("identity").splitlines()
        require((version, build) == (target["version"], target["build"]) and re.fullmatch(r"VirtualMac\d+,\d+", model) and
                virtualized == "1" and uuid.UUID(system) == uuid.UUID(data), "SSH destination is not the expected Apple VM or target")
        return {"bootSession": str(uuid.UUID(boot)).upper(), "volumeGroup": str(uuid.UUID(data)).upper()}


def transfer(guest, remote, tool, tool_sha, staged, staging_sha):
    with tool.open("rb") as source:
        guest.run("tool", remote, tool_sha, stdin=source)
    environment = dict(os.environ, COPYFILE_DISABLE="1")
    with subprocess.Popen(["/usr/bin/tar", "-cf", "-", "-C", str(staged), "journal.json", "bootstrap-payload.json", "payload"],
                          stdout=subprocess.PIPE, env=environment) as archive:
        try:
            guest.run("stage", remote, staging_sha, stdin=archive.stdout)
        finally:
            archive.stdout.close()
        require(archive.wait() == 0, "Could not stream Homebrew stage")


def evidence(guest, remote, output):
    file = output / "guest-evidence.tar.gz"
    temporary = output / "guest-evidence.partial"
    with temporary.open("wb") as stream:
        guest.run("evidence", remote, stdout=stream)
    with tarfile.open(temporary, mode="r:gz") as archive:
        journal = archive.getmember("journal.json")
        require(journal.isfile() and 0 < journal.size <= 8 * 1024 * 1024, "Invalid guest journal")
        data = archive.extractfile(journal).read()
    temporary.replace(file)
    save(output / "guest-journal.json", data)
    return json.loads(data)


def run(args, output):
    tool = args.miso.resolve(strict=True)
    recipe = read(args.recipe)
    target = recipe["target"]
    ref, archive_sha = archive_ref(recipe, args.inputs.resolve(strict=True))
    require(not output.is_relative_to(ref.parent), "Output directory must be outside the source archive")
    guest = Guest(args.guest, args.ssh_config)
    identity = guest.identity(target)
    staged = output / "staged"
    if not staged.exists():
        with tempfile.TemporaryDirectory(dir=output, prefix="stage-") as tmp:
            candidate = Path(tmp) / "staged"
            subprocess.run([tool, "base", "bootstrap", "stage", "--archive", ref.parent, "--output", candidate],
                           check=True, stdout=subprocess.DEVNULL)
            staged_receipt(candidate, target, archive_sha)
            candidate.rename(staged)
    expected = staged_receipt(staged, target, archive_sha)
    staging_sha = digest(staged / "journal.json")
    tool_sha = digest(tool)
    request = {"target": target, "identity": identity, "guest": args.guest, "recipeSHA256": digest(args.recipe),
               "misoSHA256": tool_sha, "stagingJournalSHA256": staging_sha}
    binding = output / "request.json"
    if binding.exists():
        previous = read(binding)
        require(all(previous.get(key) == value for key, value in request.items()), "Output belongs to another guest boot, recipe or installer")
        remote = previous["workspace"]
    else:
        remote = guest.text("allocate")
    require(re.fullmatch(r"/private/var/tmp/miso-bootstrap\.[A-Za-z0-9]{8}", remote), "Invalid guest workspace")
    if not binding.exists():
        json_save(binding, dict(request, workspace=remote))
    state = guest.text("state", remote)
    if state == "empty":
        transfer(guest, remote, tool, tool_sha, staged, staging_sha)
        state = "staged"
    installer_status = 0
    if state == "staged":
        with (output / "guest-stdout.json").open("wb") as stream:
            result = guest.run("install", remote, tool_sha, staging_sha, stdout=stream, check=False)
        installer_status = result.returncode
        if installer_status:
            print(f"Guest installer returned {result.returncode}; preserving original evidence", file=sys.stderr)
        state = guest.text("state", remote)
    require(state == "journal", f"Guest work is {state}; retained workspace: {remote}")
    journal = evidence(guest, remote, output)
    verify_guest(journal, target, identity, expected, staging_sha)
    require(installer_status in (0, 255), f"Guest installer exited with status {installer_status}")
    require(guest.identity(target) == identity, "Guest changed before collection completed")
    journal_sha = digest(output / "guest-journal.json")
    guest.run("clean", remote, journal_sha)
    print(f"{journal_sha}  {output / 'guest-journal.json'}")


def main():
    parser = argparse.ArgumentParser(description="Stage and install the recipe's Homebrew bootstrap on a running Apple VM.")
    for name in ("miso", "recipe", "inputs", "ssh-config", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--guest", required=True, help="Host alias for a disposable, running guest with pinned SSH and noninteractive sudo")
    args = parser.parse_args()
    os.umask(0o077)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (output / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args, output)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, tarfile.TarError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))

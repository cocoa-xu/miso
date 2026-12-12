#!/usr/bin/env python3
import argparse
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def plist(*args):
    return plistlib.loads(subprocess.check_output(args))


def data_volume(whole):
    scheme = plist("/usr/sbin/diskutil", "list", "-plist", whole)["AllDisksAndPartitions"]
    if len(scheme) != 1 or scheme[0]["DeviceIdentifier"] != Path(whole).name:
        raise ValueError("Unexpected partition map on fixture clone")
    stores = [p["DeviceIdentifier"] for p in scheme[0]["Partitions"] if p["Content"] == "Apple_APFS"]
    if len(stores) != 1:
        raise ValueError("Expected one main APFS physical store")
    for _ in range(20):
        containers = plist("/usr/sbin/diskutil", "apfs", "list", "-plist")["Containers"]
        for container in containers:
            if [p["DeviceIdentifier"] for p in container["PhysicalStores"]] == stores:
                volumes = [v["DeviceIdentifier"] for v in container["Volumes"] if v.get("Roles") == ["Data"]]
                if len(volumes) == 1:
                    return "/dev/" + volumes[0]
        time.sleep(0.5)
    raise ValueError("No unique Data volume for the attached fixture clone")


def inspect(disk, empty):
    attached = plist("/usr/bin/hdiutil", "attach", "-readonly", "-nomount", "-imagekey", "diskimage-class=CRawDiskImage", "-plist", disk)
    devices = [i["dev-entry"] for i in attached["system-entities"]
               if i.get("content-hint") == "GUID_partition_scheme" and re.fullmatch(r"/dev/disk\d+", i.get("dev-entry", ""))]
    if len(devices) != 1:
        raise ValueError("Expected one read-only fixture disk")
    whole = devices[0]
    with tempfile.TemporaryDirectory(prefix="miso-bootstrap-volume-") as folder:
        mount = Path(folder).resolve()
        try:
            volume = data_volume(whole)
            subprocess.run(["/usr/sbin/diskutil", "mount", "readOnly", "nobrowse", "-mountPoint", mount, volume],
                           check=True, stdout=subprocess.DEVNULL)
            info = plist("/usr/sbin/diskutil", "info", "-plist", volume)
            if info.get("Writable") is not False or Path(info["MountPoint"]).resolve() != mount:
                raise ValueError("Fixture Data mount is not read-only")
            directory = mount / "private/etc/ssh"
            if directory.resolve() != directory or not directory.is_dir():
                raise ValueError("Invalid system SSH directory")
            if empty:
                if any(directory.glob("ssh_host_*_key*")):
                    raise ValueError("Fixture seed already has SSH host identity; use a pristine 01-static export")
                return
            public = directory / "ssh_host_ed25519_key.pub"
            if not public.exists() and not public.is_symlink():
                return False
            if public.is_symlink() or not public.is_file() or not 0 < public.stat().st_size <= 4096:
                raise ValueError("Invalid public host key file")
            fields = public.read_text().split()
            if len(fields) < 2 or fields[0] != "ssh-ed25519" or not re.fullmatch(r"[A-Za-z0-9+/=]+", fields[1]):
                raise ValueError("Invalid public host key")
            print("miso-bootstrap-fixture", *fields[:2])
            return True
        finally:
            subprocess.run(["/usr/bin/hdiutil", "detach", whole], check=True, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Read a public SSH identity from a stopped disk or an independent APFS clone")
    parser.add_argument("--expect-empty", action="store_true")
    parser.add_argument("disk", type=Path)
    args = parser.parse_args()
    if inspect(args.disk.resolve(strict=True), args.expect_empty) is False:
        print("The guest has not persisted its public host key", file=sys.stderr)
        sys.exit(75)

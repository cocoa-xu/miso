import copy
import importlib.util
import tempfile
import unittest
from pathlib import Path


def load_script():
    script = Path(__file__).resolve().parents[2] / "Scripts/ci-bootstrap-guest.py"
    spec = importlib.util.spec_from_file_location("bootstrap_guest", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ci = load_script()


class GuestEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.target = {"version": "26.6", "build": "25G72"}
        self.identity = {"bootSession": "boot-A"}
        self.staged = {"target": self.target, "portableRubyVersion": "4.0.10"}
        self.sha = "a" * 64
        names = ("hardware-model", "virtual-machine", "boot-session", "portable-ruby-version", "network-denial", "homebrew-version", "homebrew-prefix")
        self.record = {
            "schemaVersion": 1, "operation": "guest-base-bootstrap", "status": "complete",
            "host": {"architecture": "arm64", "productVersion": "26.6", "productBuild": "25G72"},
            "result": {"target": self.target, "bootSession": "boot-A", "stagingJournalSHA256": self.sha,
                       "stagedPayload": self.staged, "execution": "booted-guest", "prefix": "/opt/homebrew",
                       "networkDenialVerified": True, "baseComplete": False, "portableRubyVersion": "4.0.10",
                       "homebrewVersion": "Homebrew"},
            "commands": [{"name": name, "result": {"exitCode": 0, "signal": 0, "timedOut": False, "cancelled": False}}
                         for name in names],
        }

    def verify(self, record):
        ci.verify_guest(record, self.target, self.identity, self.staged, self.sha)

    def test_complete_record(self):
        self.verify(self.record)

    def test_different_guest_and_failed_stages(self):
        cases = [
            ("status", "failed"), ("result.bootSession", "boot-B"), ("result.stagingJournalSHA256", "b" * 64),
            ("host.productBuild", "25G76"), ("result.baseComplete", True),
            ("result.networkDenialVerified", False), ("result.stagedPayload", {}),
        ]
        for path, value in cases:
            with self.subTest(path=path):
                record = copy.deepcopy(self.record)
                if "." in path:
                    section, key = path.split(".")
                    record[section][key] = value
                else:
                    record[path] = value
                with self.assertRaises(ValueError):
                    self.verify(record)
        self.record["commands"][0]["result"]["exitCode"] = 1
        with self.assertRaises(ValueError):
            self.verify(self.record)

    def test_archive_input_bound_to_recipe(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            file = root / "bootstrap/archive.json"
            file.parent.mkdir()
            file.write_bytes(b"archive")
            ref = {"path": "bootstrap/archive.json", "bytes": file.stat().st_size, "sha256": ci.digest(file)}
            recipe = {"schemaVersion": 1, "steps": [{"stage": "bootstrap", "files": {"archive": ref}}]}
            self.assertEqual(ci.archive_ref(recipe, root), (file, ci.digest(file)))
            ref["sha256"] = self.sha
            with self.assertRaises(ValueError):
                ci.archive_ref(recipe, root)
            ref["path"] = "../archive.json"
            with self.assertRaises(ValueError):
                ci.archive_ref(recipe, root)


if __name__ == "__main__":
    unittest.main()

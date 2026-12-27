"""Build-pipeline checks. No screen access, trust store edits or signing credentials."""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import call, patch

import macos_release as mac

TEAM = "A123456789"
KEY = "A" * 40
LABEL = f"Developer ID Application: Test ({TEAM})"
IDENTITIES = f'1) {KEY} "{LABEL}"'


class DistributionTests(unittest.TestCase):
    def test_only_matching_application_identity(self):
        for selector in (KEY, LABEL):
            self.assertEqual(mac.developer_id(IDENTITIES, selector, TEAM), KEY)
        for lines, selector, team in [
            ("", KEY, TEAM), (IDENTITIES, "-", TEAM),
            (IDENTITIES, KEY, "B123456789"), (IDENTITIES, KEY, ""),
            (IDENTITIES.replace("Application", "Installer"), KEY, TEAM),
            (IDENTITIES * 2, LABEL, TEAM),
        ]:
            with self.assertRaises(ValueError):
                mac.developer_id(lines, selector, team)

    @patch.object(mac, "run")
    def test_preflight_requires_credentials_and_one_baseline(self, run):
        run.return_value = IDENTITIES
        with patch.dict(os.environ, {"ETCH_SIGN_IDENTITY": KEY}):
            for profile, old, first in [("", None, True), ("profile", None, False),
                                        ("profile", Path("old"), True)]:
                with self.assertRaises(ValueError):
                    mac.preflight(TEAM, profile, old, first, 214)
            self.assertEqual(mac.preflight(TEAM, "profile", None, True, 214), KEY)
        self.assertFalse(any(c.args[0] == "cargo" for c in run.call_args_list))

    @patch.object(mac, "run")
    def test_signed_code_requires_runtime_timestamp_and_apple_chain(self, run):
        run.return_value = "Timestamp=now\nCodeDirectory v=20500 flags=0x10000(runtime) hashes=1"
        app = Path("Etch.app")
        mac.check_identity(app, mac.APP_ID, TEAM)
        requirement = run.call_args_list[0].args[-2]
        for expected in (mac.APP_ID, TEAM, "anchor apple generic", "100.6.1.13", "100.6.2.6"):
            self.assertIn(expected, requirement)
        for missing in ["Timestamp=now", "CodeDirectory flags=0x10000(runtime)"]:
            run.return_value = missing
            with self.assertRaises(ValueError):
                mac.check_identity(app, mac.APP_ID, TEAM)

    @patch.object(mac, "run")
    def test_adhoc_dr_rejected(self, run):
        for line in ("", '# designated => cdhash H"abcd"', 'designated => cdhash H"abcd"'):
            run.return_value = line
            with self.assertRaises(ValueError):
                mac.designated(Path("preview"))

    @patch.object(mac, "run")
    @patch.object(mac, "check_app")
    def test_previous_and_next_requirements_are_both_evaluated(self, check, run):
        check.side_effect = [214, 215]
        old, new = Path("old"), Path("new")
        run.side_effect = ["designated => old", "", "designated => new", ""]
        mac.check_upgrade(old, new, TEAM)
        self.assertEqual([c.args[-2:] for c in run.call_args_list if "-R" in c.args],
                         [("=old", new), ("=new", old)])
        for values in ([214, 214], [215, 214]):
            check.side_effect = values
            with self.assertRaises(ValueError):
                mac.check_upgrade(old, new, TEAM)
        check.side_effect = [214, 215]
        run.side_effect = ["designated => old", subprocess.CalledProcessError(1, "codesign")]
        with self.assertRaises(subprocess.CalledProcessError):
            mac.check_upgrade(old, new, TEAM)

    @patch.object(mac, "run")
    def test_notary_refusal_never_staples(self, run):
        for result in ('{"id":"1","status":"Invalid"}', '{"status":"Accepted"}',
                       '{"id":"1","status":"In Progress"}', "not JSON"):
            run.reset_mock()
            run.return_value = result
            with self.assertRaises(ValueError):
                mac.notarize("a.zip", "a.app", "profile")
            self.assertEqual(run.call_count, 1)

    @patch.object(mac, "run")
    def test_accepted_ticket_must_staple_and_validate(self, run):
        accepted = '{"id":"ticket","status":"Accepted"}'
        run.return_value = accepted
        self.assertEqual(mac.notarize("a.zip", "a.app", "profile"), "ticket")
        self.assertEqual(run.call_args_list[-2:], [
            call("xcrun", "stapler", "staple", "a.app"),
            call("xcrun", "stapler", "validate", "a.app")])
        run.side_effect = [accepted, "", subprocess.CalledProcessError(1, "stapler")]
        with self.assertRaises(subprocess.CalledProcessError):
            mac.notarize("a.zip", "a.app", "profile")

    @unittest.skipUnless(sys.platform == "darwin", "requires codesign")
    def test_rebuilt_adhoc_bundle_is_never_an_upgrade_baseline(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["xcrun", "clang", "-x", "c", "-", "-o", root / "etch-desktop"],
                           input=b"int main(void) {return 0;}", check=True)
            (root / "EtchOCRHelper").write_bytes((root / "etch-desktop").read_bytes())
            (root / "EtchOCRHelper").chmod(0o755)
            identifier = "com.etch.screenshot.test.signing"
            apps = [mac.assemble(root / str(b), root, "Test", identifier, "-", "3.0.0", b)
                    for b in (214, 215)]
            for app in apps:
                with self.assertRaises(ValueError):
                    mac.designated(app)
                with self.assertRaises(subprocess.CalledProcessError):
                    mac.check_app(app, identifier, TEAM)
            signatures = [mac.run("codesign", "-d", "-r-", a, capture=True).split("=>")[-1]
                          for a in apps]
            self.assertNotEqual(*signatures)


if __name__ == "__main__":
    unittest.main()

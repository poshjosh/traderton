import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UUID = "11111111-2222-3333-4444-555555555555"


class MountDataTests(unittest.TestCase):
    """Runs mount-data.sh with PATH-mocked disk tools; paths are redirected into a temp dir."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.commands = self.directory / "bin"
        self.commands.mkdir()
        self.calls = self.directory / "calls.log"
        self.calls.touch()
        self.srv = self.directory / "srv"
        self.fstab = self.directory / "fstab"
        self.fstab.touch()
        self.volume = self.directory / "scsi-0HC_Volume_1"
        self.volume.touch()
        # -b needs a real block device; a regular file stands in for it.
        script = (ROOT / "mount-data.sh").read_text()
        for needle in ('-b "$device"',):
            self.assertIn(needle, script)
        script = (script.replace('-b "$device"', '-e "$device"')
                  .replace("/dev/disk/by-id/scsi-0HC_Volume_*", f"{self.directory}/scsi-0HC_Volume_*")
                  .replace("/srv/traderton", str(self.srv)).replace("/etc/fstab", str(self.fstab)))
        self.script = self.directory / "mount-data.sh"
        self.script.write_text(script)
        self.state = {"MOCK_CALLS": str(self.calls), "MOCK_STATE": str(self.directory / "formatted"),
                      "MOCK_MOUNTED": "0", "MOCK_TYPE": "", "MOCK_BLKID_RC": "0", "MOCK_WIPEFS": "",
                      "MOCK_WIPEFS_RC": "0", "MOCK_UUID": UUID}
        self.mock("readlink", 'printf "%s\\n" "$2"\n')
        self.mock("sleep", "exit 0\n")
        self.mock("mkfs.ext4", 'echo "mkfs $*" >> "$MOCK_CALLS"; touch "$MOCK_STATE"\n')
        self.mock("mount", 'echo "mount $*" >> "$MOCK_CALLS"\n')
        self.mock("mountpoint", '[[ "$MOCK_MOUNTED" == 1 ]]\n')
        self.mock("findmnt", 'printf "%s\\n" "$MOCK_UUID"\n')
        self.mock("wipefs", 'printf "%s" "$MOCK_WIPEFS"; exit "$MOCK_WIPEFS_RC"\n')
        self.mock("blkid", """
if [[ "$2" == UUID ]]; then printf '%s\\n' "$MOCK_UUID"; exit 0; fi
if [[ -e "$MOCK_STATE" ]]; then echo ext4; exit 0; fi
[[ -n "$MOCK_TYPE" ]] && printf '%s\\n' "$MOCK_TYPE"
exit "$MOCK_BLKID_RC"
""")

    def mock(self, name, body):
        path = self.commands / name
        path.write_text("#!/usr/bin/env bash\n" + body)
        path.chmod(0o700)

    def run_script(self, **overrides):
        env = {**os.environ, **self.state, **overrides, "PATH": f"{self.commands}:{os.environ['PATH']}"}
        return subprocess.run(["bash", str(self.script)], env=env, capture_output=True, text=True, check=False)

    def recorded(self):
        return self.calls.read_text()

    def test_blank_volume_is_formatted_then_mounted(self):
        result = self.run_script(MOCK_BLKID_RC="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"mkfs -F {self.volume}", self.recorded())
        self.assertIn(f"mount -o noatime UUID={UUID}", self.recorded())

    def test_blkid_errors_never_reach_mkfs(self):
        for status in ("1", "4", "8", "127"):
            with self.subTest(blkid_status=status):
                result = self.run_script(MOCK_BLKID_RC=status)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("refusing to format", result.stderr)
                self.assertNotIn("mkfs", self.recorded())

    def test_unidentified_signature_blocks_mkfs(self):
        result = self.run_script(MOCK_BLKID_RC="2", MOCK_WIPEFS="DEVICE OFFSET TYPE\n0x0 zfs_member\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("mkfs", self.recorded())

    def test_wipefs_failure_blocks_mkfs(self):
        result = self.run_script(MOCK_BLKID_RC="2", MOCK_WIPEFS_RC="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("mkfs", self.recorded())

    def test_other_filesystem_is_never_reformatted(self):
        result = self.run_script(MOCK_TYPE="xfs")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unexpected data volume filesystem", result.stderr)
        self.assertNotIn("mkfs", self.recorded())

    def test_already_mounted_volume_is_left_alone_and_rerun_is_idempotent(self):
        self.fstab.write_text(f"UUID={UUID} {self.srv} ext4 noatime,nofail 0 2\n")
        for _ in range(2):
            result = self.run_script(MOCK_TYPE="ext4", MOCK_MOUNTED="1")
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.recorded(), "")
        self.assertEqual(self.fstab.read_text().count(UUID), 1)
        self.assertTrue((self.srv / "postgres").is_dir())
        self.assertTrue((self.srv / "redis").is_dir())

    def test_mounted_wrong_volume_aborts(self):
        self.mock("findmnt", "echo 99999999-0000-0000-0000-000000000000\n")
        result = self.run_script(MOCK_TYPE="ext4", MOCK_MOUNTED="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Wrong volume mounted", result.stderr)


if __name__ == "__main__":
    unittest.main()

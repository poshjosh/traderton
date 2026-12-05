import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SHA = "a" * 40
RUNTIME = ("compose.yaml deploy-on-host.sh mount-data.sh backup-env.sh backup.sh backup-job.sh backup-alert.sh "
           "backup-health.sh check-backup-success.sh docker-data.conf traderton-data.service "
           "traderton-backup.service traderton-backup-alert.service traderton-backup.timer "
           "traderton-backup-health.service traderton-backup-health.timer").split()


class DeployScriptBackupEnvTests(unittest.TestCase):
    """Runs scripts/deploy.sh from a temp copy of infra/hetzner with terraform/scp/ssh stubbed."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.tree = Path(self.temp.name) / "hetzner"
        (self.tree / "scripts").mkdir(parents=True)
        for name in ("deploy.sh", "_ssh_opts.sh", "wait-for-build.sh"):
            shutil.copy(ROOT / "scripts" / name, self.tree / "scripts" / name)
        for name in RUNTIME + ["Caddyfile.staging", "Caddyfile.production"]:
            (self.tree / name).write_text("x\n")
        for env in ("staging", "production"):
            (self.tree / f".env.{env}").write_text("RUNTIME=1\n")
        self.bin = Path(self.temp.name) / "bin"
        self.bin.mkdir()
        self.calls = Path(self.temp.name) / "calls.log"
        self.calls.touch()
        self.mock("terraform", '[[ "$1" == output ]] && echo 203.0.113.7\nexit 0\n')
        self.mock("scp", 'echo "scp $*" >> "$MOCK_CALLS"\n')
        self.mock("ssh", 'echo "ssh $*" >> "$MOCK_CALLS"\n')
        self.env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "HOME": self.temp.name,
                    "MOCK_CALLS": str(self.calls), "TF_BACKEND_BUCKET": "bucket", "BACKEND_ENV_FILE": "/nonexistent"}
        self.env.pop("TRADERTON_ENV", None)

    def mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/usr/bin/env bash\n" + body)
        path.chmod(0o700)

    def deploy(self, env):
        return subprocess.run(["bash", str(self.tree / "scripts" / "deploy.sh"), "--env", env,
                               "--release-sha", SHA], cwd=self.tree, env=self.env, capture_output=True,
                              text=True, check=False)

    def backup_upload(self, env):
        suffix = f"/opt/traderton/{env}/.env.backup"
        lines = [line for line in self.calls.read_text().splitlines() if line.startswith("scp") and line.endswith(suffix)]
        return lines[0] if lines else None

    def test_production_without_its_own_backup_file_fails_even_if_a_shared_one_exists(self):
        (self.tree / ".env.backup").write_text("RESTIC_REPOSITORY=s3:x/traderton/staging\n")
        result = self.deploy("production")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env.backup.production", result.stderr)
        self.assertIn("never used for production", result.stderr)
        self.assertEqual(self.calls.read_text(), "")

    def test_production_uploads_its_own_backup_file(self):
        (self.tree / ".env.backup.production").write_text("RESTIC_REPOSITORY=s3:x/traderton/production\n")
        (self.tree / ".env.backup").write_text("RESTIC_REPOSITORY=s3:x/traderton/staging\n")
        result = self.deploy("production")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("WARNING: DEPRECATED", result.stderr)
        self.assertIn(f"{self.tree}/.env.backup.production root@203.0.113.7:", self.backup_upload("production"))

    def test_staging_falls_back_to_the_shared_file_with_a_loud_warning(self):
        (self.tree / ".env.backup").write_text("RESTIC_REPOSITORY=s3:x/traderton/staging\n")
        result = self.deploy("staging")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WARNING: DEPRECATED", result.stderr)
        self.assertIn(f"{self.tree}/.env.backup root@203.0.113.7:", self.backup_upload("staging"))

    def test_staging_prefers_its_own_backup_file_without_warning(self):
        (self.tree / ".env.backup.staging").write_text("RESTIC_REPOSITORY=s3:x/traderton/staging\n")
        (self.tree / ".env.backup").write_text("RESTIC_REPOSITORY=s3:x/traderton/production\n")
        result = self.deploy("staging")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("DEPRECATED", result.stderr)
        self.assertIn(f"{self.tree}/.env.backup.staging root@203.0.113.7:", self.backup_upload("staging"))

    def test_staging_with_no_backup_file_at_all_fails_before_uploading(self):
        result = self.deploy("staging")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("backup env file not found", result.stderr)
        self.assertEqual(self.calls.read_text(), "")


if __name__ == "__main__":
    unittest.main()

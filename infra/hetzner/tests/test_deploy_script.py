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


class DeployScriptTestBase(unittest.TestCase):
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
        # deploy.sh sources the real backup-env.sh (assert_backup_uri_for_env) when generating the file.
        shutil.copy(ROOT / "backup-env.sh", self.tree / "backup-env.sh")
        for env in ("staging", "production"):
            (self.tree / f".env.{env}").write_text("RUNTIME=1\n")
        self.bin = Path(self.temp.name) / "bin"
        self.bin.mkdir()
        self.calls = Path(self.temp.name) / "calls.log"
        self.calls.touch()
        # `terraform output -raw <name>`: public_ip is fixed; backup_* come from MOCK_* env vars (empty = not provisioned).
        self.mock("terraform", '''if [[ "$1" == output ]]; then
  case "$3" in
    public_ip) echo 203.0.113.7;;
    backup_s3_uri) [[ -z "${MOCK_URI_FAIL:-}" ]] || { echo "Error: output failed" >&2; exit 1; }; printf '%s' "${MOCK_URI:-}";;
    backup_access_key_id) printf '%s' "${MOCK_KEY_ID:-}";;
    backup_secret_access_key) printf '%s' "${MOCK_SECRET:-}";;
    backup_aws_region) printf '%s' "${MOCK_REGION:-}";;
  esac
fi
exit 0
''')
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


class DeployScriptBackupEnvTests(DeployScriptTestBase):
    def test_production_without_its_own_backup_file_fails_even_if_a_shared_one_exists(self):
        (self.tree / ".env.backup").write_text("BACKUP_S3_URI=s3://x/traderton/staging\n")
        result = self.deploy("production")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env.backup.production", result.stderr)
        self.assertIn("plan-apply.sh --env production", result.stderr)
        self.assertEqual(self.calls.read_text(), "")
        self.assertFalse((self.tree / ".env.backup.production").exists())

    def test_production_uploads_its_own_backup_file(self):
        (self.tree / ".env.backup.production").write_text("BACKUP_S3_URI=s3://x/traderton/production\n")
        (self.tree / ".env.backup").write_text("BACKUP_S3_URI=s3://x/traderton/staging\n")
        result = self.deploy("production")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("WARNING: DEPRECATED", result.stderr)
        self.assertIn(f"{self.tree}/.env.backup.production root@203.0.113.7:", self.backup_upload("production"))

    def test_staging_falls_back_to_the_shared_file_with_a_loud_warning(self):
        (self.tree / ".env.backup").write_text("BACKUP_S3_URI=s3://x/traderton/staging\n")
        result = self.deploy("staging")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WARNING: DEPRECATED", result.stderr)
        self.assertIn(f"{self.tree}/.env.backup root@203.0.113.7:", self.backup_upload("staging"))

    def test_staging_prefers_its_own_backup_file_without_warning(self):
        (self.tree / ".env.backup.staging").write_text("BACKUP_S3_URI=s3://x/traderton/staging\n")
        (self.tree / ".env.backup").write_text("BACKUP_S3_URI=s3://x/traderton/production\n")
        result = self.deploy("staging")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("DEPRECATED", result.stderr)
        self.assertIn(f"{self.tree}/.env.backup.staging root@203.0.113.7:", self.backup_upload("staging"))

    def test_staging_with_no_backup_file_at_all_fails_before_uploading(self):
        result = self.deploy("staging")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Terraform has no backup bucket outputs for staging", result.stderr)
        self.assertIn("plan-apply.sh --env staging", result.stderr)
        self.assertEqual(self.calls.read_text(), "")
        self.assertFalse((self.tree / ".env.backup.staging").exists())


class GeneratedBackupEnvTests(DeployScriptTestBase):
    """deploy.sh writes .env.backup.<env> from Terraform outputs when it is missing."""
    KEY_ID = "AKIAIOSFODNN7EXAMPLE"
    SECRET = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

    def provision(self, env, **overrides):
        values = {"MOCK_URI": f"s3://traderton-{env}-backups/traderton/{env}", "MOCK_KEY_ID": self.KEY_ID,
                  "MOCK_SECRET": self.SECRET, "MOCK_REGION": "eu-central-1"}
        self.env.update({**values, **overrides})

    def generated(self, env):
        return self.tree / f".env.backup.{env}"

    def test_generates_the_file_with_mode_600_and_uploads_it_without_leaking_secrets(self):
        for env in ("production", "staging"):
            with self.subTest(env=env):
                self.calls.write_text("")
                self.provision(env)
                result = self.deploy(env)
                self.assertEqual(result.returncode, 0, result.stderr)
                path = self.generated(env)
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                text = path.read_text()
                for line in (f"BACKUP_S3_URI=s3://traderton-{env}-backups/traderton/{env}", f"AWS_ACCESS_KEY_ID={self.KEY_ID}",
                             f"AWS_SECRET_ACCESS_KEY={self.SECRET}", "AWS_DEFAULT_REGION=eu-central-1", "ALERT_TO=", "ALERT_SMTP_PORT=587"):
                    self.assertIn(line + "\n", text)
                for secret in (self.SECRET, self.KEY_ID):
                    self.assertNotIn(secret, result.stdout)
                    self.assertNotIn(secret, result.stderr)
                    self.assertNotIn(secret, self.calls.read_text())
                self.assertIn(f"{path} root@203.0.113.7:", self.backup_upload(env))

    def test_generated_file_passes_the_per_env_uri_guard(self):
        self.provision("production")
        self.assertEqual(self.deploy("production").returncode, 0)
        check = subprocess.run(["bash", "-c", 'source ./backup-env.sh; set -a; source "$1"; set +a; '
                                'assert_backup_uri_for_env production "$BACKUP_S3_URI" && [[ -n $AWS_SECRET_ACCESS_KEY && $AWS_DEFAULT_REGION == eu-central-1 ]]',
                                "_", str(self.generated("production"))], cwd=self.tree, capture_output=True, text=True, check=False)
        self.assertEqual(check.returncode, 0, check.stderr)

    def test_an_existing_file_wins_and_is_never_overwritten(self):
        self.generated("production").write_text("BACKUP_S3_URI=s3://hand/made/production\n")
        self.provision("production")
        result = self.deploy("production")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.generated("production").read_text(), "BACKUP_S3_URI=s3://hand/made/production\n")
        self.assertNotIn("Generated", result.stdout)

    def test_empty_outputs_fail_clearly_and_write_nothing(self):
        self.provision("production", MOCK_URI="", MOCK_KEY_ID="", MOCK_SECRET="")
        result = self.deploy("production")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("backup_bucket_enabled = false, or not applied yet", result.stderr)
        self.assertIn("bash plan-apply.sh --env production", result.stderr)
        self.assertFalse(self.generated("production").exists())
        self.assertEqual(self.calls.read_text(), "")

    def test_unreadable_outputs_point_at_plan_apply_and_never_print_secrets(self):
        self.provision("production", MOCK_URI_FAIL="1")
        result = self.deploy("production")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("plan-apply.sh --env production", result.stderr)
        self.assertNotIn(self.SECRET, result.stdout + result.stderr)
        self.assertFalse(self.generated("production").exists())

    def test_a_uri_for_the_other_env_is_refused_without_writing_the_file(self):
        self.provision("production", MOCK_URI="s3://traderton-production-backups/traderton/staging")
        result = self.deploy("production")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.generated("production").exists())
        self.assertEqual(self.calls.read_text(), "")

    def test_malformed_values_are_refused_without_writing_or_echoing_them(self):
        bad_secret = "abc$(touch /tmp/pwned)defghijklmnopqrstuv"
        self.provision("production", MOCK_SECRET=bad_secret)
        result = self.deploy("production")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unexpected format", result.stderr)
        self.assertNotIn(bad_secret, result.stdout + result.stderr)
        self.assertFalse(self.generated("production").exists())
        self.assertEqual([p.name for p in self.tree.iterdir() if p.name.startswith(".env.backup")], [])

    def test_staging_shared_file_fallback_still_wins_over_generation(self):
        (self.tree / ".env.backup").write_text("BACKUP_S3_URI=s3://x/traderton/staging\n")
        self.provision("staging")
        result = self.deploy("staging")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WARNING: DEPRECATED", result.stderr)
        self.assertFalse(self.generated("staging").exists())

    def test_production_never_uses_the_shared_file_even_when_outputs_exist(self):
        (self.tree / ".env.backup").write_text("BACKUP_S3_URI=s3://x/traderton/staging\n")
        self.provision("production")
        result = self.deploy("production")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{self.generated('production')} root@203.0.113.7:", self.backup_upload("production"))


if __name__ == "__main__":
    unittest.main()

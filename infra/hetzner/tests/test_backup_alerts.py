import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent
ENVS = ("staging", "production")
UNITS = ("traderton-data.service", "traderton-backup.service", "traderton-backup-alert.service",
         "traderton-backup-health.service", "traderton-backup.timer", "traderton-backup-health.timer")
class BackupAlertTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.commands = self.directory / "bin"
        self.commands.mkdir()
        self.etc = self.directory / "etc"
        self.etc.mkdir()
        self.environment = {**os.environ, "PATH": f"{self.commands}:{os.environ['PATH']}",
                            "ALERT_LOG": str(self.directory / "alert.log"),
                            "MOCK_OWNER": "0"}
        self.mock("stat", 'if [[ "$2" == %u ]]; then printf "%s\\n" "$MOCK_OWNER"; else printf "600\\n"; fi\n')
        self.mock("logger", 'printf "%s\\n" "$*" >> "$ALERT_LOG"\n')
    def mock(self, name, body):
        path = self.commands / name
        path.write_text("#!/usr/bin/env bash\n" + body)
        path.chmod(0o700)
    def run_script(self, script, *args):
        return subprocess.run(["bash", str(script), *map(str, args)], cwd=self.directory,
                              env=self.environment, capture_output=True, text=True, check=False)
    def add_marker(self, env):
        (self.etc / f"traderton-{env}").mkdir(exist_ok=True)
        (self.etc / f"traderton-{env}" / "host-marker").touch()
    def install(self, env, *scripts, hostname=None):
        """Make this directory look like the <env> host: one marker, matching hostname,
        backup-env.sh with its marker root pointed at the temp /etc, plus the given scripts."""
        self.add_marker(env)
        self.mock("hostname", f"echo {hostname or 'traderton-' + env}\n")
        self.mock("date", "echo 2026-09-25T00:00:00Z\n")
        resolver = (ROOT / "backup-env.sh").read_text()
        self.assertIn("traderton_marker_root=/etc\n", resolver)
        (self.directory / "backup-env.sh").write_text(
            resolver.replace("traderton_marker_root=/etc\n", f"traderton_marker_root={self.etc}\n"))
        for script in scripts:
            shutil.copy(ROOT / script, self.directory / script)
    def alert_log(self):
        return (self.directory / "alert.log").read_text()
    def test_failure_alert_reaches_configured_email_for_each_env(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.install(env, "backup-alert.sh")
                (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\n")
                self.mock("sendmail", 'printf "%s\\n" "$*" > "$ALERT_LOG"\ncat >> "$ALERT_LOG"\n')
                result = self.run_script(self.directory / "backup-alert.sh", "failed")
                self.assertEqual(result.returncode, 0, result.stderr)
                sent = self.alert_log()
                self.assertIn(f"Subject: Traderton {env} backup failed", sent)
                self.assertIn(f"From: traderton-{env}@localhost", sent)
                self.assertIn("ops@example.test", sent)
    def test_configured_alert_from_overrides_the_default(self):
        self.install("production", "backup-alert.sh")
        (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\nALERT_FROM=traderton@example.test\n")
        self.mock("sendmail", 'printf "%s\\n" "$*" > "$ALERT_LOG"\ncat >> "$ALERT_LOG"\n')
        self.assertEqual(self.run_script(self.directory / "backup-alert.sh", "stale").returncode, 0)
        self.assertIn("From: traderton@example.test", self.alert_log())
        self.assertIn("Subject: Traderton production backup stale", self.alert_log())
    def test_missing_channel_fails_closed_without_delivery(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.install(env, "backup-alert.sh")
                (self.directory / ".env.backup").write_text("ALERT_TO=\n")
                self.mock("sendmail", 'touch "$ALERT_LOG"\n')
                result = self.run_script(self.directory / "backup-alert.sh", "failed")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Traderton {env} backup failed: ALERT_TO not configured", self.alert_log())
    def test_alert_without_env_backup_or_sendmail_degrades_to_syslog(self):
        # Production hosts have no .env.backup (before this fix) and no sendmail/mail.
        self.install("production", "backup-alert.sh")
        self.mock("sendmail", "exit 127\n")
        (self.commands / "sendmail").unlink()
        result = self.run_script(self.directory / "backup-alert.sh", "failed")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Traderton production backup failed: ALERT_TO not configured", self.alert_log())
    def test_failed_sendmail_delivery_logs_a_fallback_alert(self):
        self.install("staging", "backup-alert.sh")
        (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\n")
        self.mock("sendmail", "cat > /dev/null\nexit 22\n")
        self.mock("mail", "exit 22\n")
        self.mock("mailx", "exit 22\n")
        result = self.run_script(self.directory / "backup-alert.sh", "failed")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no sendmail/mail available", self.alert_log())
    def test_unit_templates_render_for_each_env_with_paths_and_failure_hook(self):
        for env in ENVS:
            with self.subTest(env=env):
                rendered = {unit: subprocess.run(["sed", f"s/@ENV@/{env}/g", str(ROOT / unit)],
                                                 capture_output=True, text=True, check=True).stdout
                            for unit in UNITS}
                for unit, text in rendered.items():
                    self.assertNotIn("@ENV@", text, unit)
                    self.assertNotIn("staging" if env == "production" else "production", text, unit)
                self.assertIn("OnFailure=traderton-backup-alert.service", rendered["traderton-backup.service"])
                self.assertIn(f"ExecStart=/bin/bash /opt/traderton/{env}/backup-alert.sh failed",
                              rendered["traderton-backup-alert.service"])
                self.assertIn(f"ExecStart=/bin/bash /opt/traderton/{env}/backup-health.sh",
                              rendered["traderton-backup-health.service"])
                self.assertIn(f"ExecStart=/bin/bash /opt/traderton/{env}/backup.sh",
                              rendered["traderton-backup.service"])
                self.assertIn(f"ExecStart=/bin/bash /opt/traderton/{env}/mount-data.sh",
                              rendered["traderton-data.service"])
                self.assertIn(f"Traderton {env}", rendered["traderton-backup.timer"])
        self.assertIn("render_unit \"$unit\"", (ROOT / "deploy-on-host.sh").read_text())
    def prepare_job(self, env):
        self.install(env, "backup-job.sh", "backup-alert.sh")
        (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\n")
        self.mock("sendmail", 'printf "%s\\n" "$*" >> "$ALERT_LOG"\ncat >> "$ALERT_LOG"\n')
    def test_backup_mount_and_upload_failures_are_reported_by_systemd_alert(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.prepare_job(env)
                self.mock("mountpoint", "exit 1\n")
                self.assertNotEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
                self.assertFalse((self.directory / "alert.log").exists())
                self.assertEqual(self.run_script(self.directory / "backup-alert.sh", "failed").returncode, 0)
                self.assertIn(f"Traderton {env} backup failed", self.alert_log())
                (self.directory / "alert.log").unlink()
                self.mock("mountpoint", "exit 0\n")
                self.mock("mktemp", 'mkdir -p "$MOCK_TEMP_DIR"; printf "%s\\n" "$MOCK_TEMP_DIR"\n')
                self.mock("docker", 'exit 0\n')
                self.mock("restic", 'exit 1\n')
                self.environment["MOCK_TEMP_DIR"] = str(self.directory / "dump")
                self.assertNotEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
                self.assertEqual(self.run_script(self.directory / "backup-alert.sh", "failed").returncode, 0)
                self.assertIn(f"Traderton {env} backup failed", self.alert_log())
    def test_backup_job_uses_the_env_specific_env_file_and_restic_tag(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.prepare_job(env)
                calls = self.directory / "calls.log"
                self.mock("mountpoint", "exit 0\n")
                self.mock("mktemp", 'mkdir -p "$MOCK_TEMP_DIR"; printf "%s\\n" "$MOCK_TEMP_DIR"\n')
                self.mock("docker", f'printf "docker %s\\n" "$*" >> "{calls}"\n')
                self.mock("restic", f'printf "restic %s\\n" "$*" >> "{calls}"\n')
                self.mock("touch", f'printf "touch %s\\n" "$*" >> "{calls}"\n')
                self.environment["MOCK_TEMP_DIR"] = str(self.directory / "dump")
                result = self.run_script(self.directory / "backup-job.sh")
                self.assertEqual(result.returncode, 0, result.stderr)
                lines = calls.read_text().splitlines()
                other = "production" if env == "staging" else "staging"
                docker_lines = [line for line in lines if line.startswith("docker")]
                self.assertEqual(len(docker_lines), 3)
                for line in docker_lines:
                    self.assertIn(f"--env-file .env.{env} ", line)
                self.assertTrue(any(line.startswith(f"restic backup --tag traderton-{env} ") for line in lines), lines)
                self.assertIn(f"restic forget --tag traderton-{env} --keep-daily 7 --keep-weekly 4 "
                              "--keep-monthly 6 --prune", lines)
                self.assertNotIn(other, calls.read_text())
                self.assertIn("touch /srv/traderton/backup-last-success", lines)
    def test_preflight_failure_can_alert_without_backup_credentials(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.install(env, "backup.sh", "backup-alert.sh")
                (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\n")
                self.mock("id", "printf '0\\n'\n")
                self.mock("sendmail", 'printf "%s\\n" "$*" >> "$ALERT_LOG"\ncat >> "$ALERT_LOG"\n')
                self.assertIn("Missing backup credential", self.run_script(self.directory / "backup.sh").stderr)
                self.assertEqual(self.run_script(self.directory / "backup-alert.sh", "failed").returncode, 0)
                self.assertIn(f"Traderton {env} backup failed", self.alert_log())
    def test_scripts_fail_closed_when_the_host_identity_is_not_unambiguous(self):
        scripts = ("backup.sh", "backup-job.sh", "backup-health.sh", "backup-alert.sh")
        def two_markers(env): self.add_marker("production" if env == "staging" else "staging")
        cases = {
            "no marker": (lambda env: None, "no ", None),
            "two markers": (two_markers, "Ambiguous", None),
            "hostname mismatch": (lambda env: None, "hostname", "traderton-other"),
            "unsupported env": (lambda env: None, "Unsupported", None),
        }
        for env in ENVS:
            for name, (extra, message, hostname) in cases.items():
                for script in scripts:
                    with self.subTest(env=env, case=name, script=script):
                        self.setUp()
                        self.install(env, *scripts, hostname=hostname)
                        if name == "no marker":
                            (self.etc / f"traderton-{env}" / "host-marker").unlink()
                        elif name == "unsupported env":
                            (self.etc / f"traderton-{env}" / "host-marker").unlink()
                            (self.etc / f"traderton-{env}").rmdir()
                            self.add_marker("dev")
                            self.mock("hostname", "echo traderton-dev\n")
                        extra(env)
                        (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\n")
                        self.mock("id", "printf '0\\n'\n")
                        self.mock("mountpoint", "exit 0\n")
                        self.mock("docker", "touch docker.ran\n")
                        self.mock("restic", "touch restic.ran\n")
                        self.mock("sendmail", "touch sendmail.ran\n")
                        args = ("failed",) if script == "backup-alert.sh" else ()
                        result = self.run_script(self.directory / script, *args)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(any((self.directory / ran).exists()
                                             for ran in ("docker.ran", "restic.ran", "sendmail.ran")))
                        if script != "backup-alert.sh":
                            self.assertIn(message, result.stderr)
    def write_deploy_fixture(self, env, backup_env=None, owner="0"):
        self.install(env)
        self.mock("id", "echo 0\n")
        self.mock("ufw", "exit 0\n")
        self.environment["MOCK_OWNER"] = owner
        (self.directory / f".env.{env}").write_text(
            "POSTGRES_PASSWORD=fixture\nREDIS_URL=redis://fixture\nBOUNDARY_CONSUMER_ID=fixture\n"
            "BOUNDARY_KEY_ID=fixture\nBOUNDARY_SIGNING_SECRET=fixture\n"
            f"CREDENTIAL_ENCRYPTION_KEY={'e' * 64}\nGHCR_USERNAME=fixture\nGHCR_TOKEN=fixture\n")
        deploy = (ROOT / "deploy-on-host.sh").read_text().replace(
            "/etc/traderton-${env}/host-marker", str(self.etc / f"traderton-{env}" / "host-marker"))
        (self.directory / "deploy.sh").write_text(deploy)
        if backup_env is not None:
            (self.directory / ".env.backup").write_text(backup_env)
    def test_deploy_refuses_without_a_usable_backup_env_file_before_installing_units(self):
        sha = "a" * 40
        for env in ENVS:
            other = "production" if env == "staging" else "staging"
            cases = {
                "missing": (None, "0", "Provide root-owned .env.backup"),
                "not root-owned": ("RESTIC_REPOSITORY=s3:x/traderton/%s\n" % env, "1000", "Provide root-owned .env.backup"),
                "no repository": ("RESTIC_PASSWORD=x\n", "0", "Missing RESTIC_REPOSITORY"),
                "other env repository": (f"RESTIC_REPOSITORY=s3:x/traderton/{other}\n", "0", f"references '{other}'"),
            }
            for name, (backup_env, owner, message) in cases.items():
                with self.subTest(env=env, case=name):
                    self.setUp()
                    # .env.<env> stays root-owned: only the backup file's owner varies.
                    self.write_deploy_fixture(env, backup_env)
                    self.mock("stat", 'if [[ "$2" == %u ]]; then if [[ "$3" == .env.backup ]]; then '
                              f'printf "%s\\n" "{owner}"; else printf "0\\n"; fi; else printf "600\\n"; fi\n')
                    self.mock("systemctl", 'touch systemctl.ran\n')
                    self.mock("install", 'touch install.ran\n')
                    result = self.run_script(self.directory / "deploy.sh", f"--confirm-{env}", sha)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)
                    self.assertFalse((self.directory / "systemctl.ran").exists())
                    self.assertFalse((self.directory / "install.ran").exists())
    def test_deploy_accepts_the_matching_env_repository_past_the_backup_check(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.write_deploy_fixture(env, f"RESTIC_REPOSITORY=s3:x/traderton/{env}\n")
                result = self.run_script(self.directory / "deploy.sh", f"--confirm-{env}", "a" * 40)
                # Stops later (no Caddyfile in the fixture), but not at the backup check.
                self.assertNotIn(".env.backup", result.stderr)
    def test_rejects_non_root_owned_env_files_before_sourcing(self):
        self.install("staging", "backup.sh")
        self.mock("id", "printf '0\\n'\n")
        self.environment["MOCK_OWNER"] = "1000"
        (self.directory / ".env.backup").write_text("SHOULD_NOT_SOURCE=1\n")
        result = self.run_script(self.directory / "backup.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root-owned", result.stderr)
        self.assertNotIn("SHOULD_NOT_SOURCE", result.stderr)
        self.write_deploy_fixture("staging", "RESTIC_REPOSITORY=s3:x/traderton/staging\n", owner="1000")
        result = self.run_script(self.directory / "deploy.sh", "--confirm-staging", "a" * 40)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root-owned", result.stderr)
        self.environment["MOCK_OWNER"] = "0"
        self.assertIn("Missing backup credential", self.run_script(self.directory / "backup.sh").stderr)
    def test_health_rejects_non_root_owned_backup_configuration_before_sourcing(self):
        self.install("production", "backup-health.sh")
        (self.directory / ".env.backup").write_text("exit 77\n")
        self.mock("id", "printf '0\\n'\n")
        self.environment["MOCK_OWNER"] = "1000"
        result = self.run_script(self.directory / "backup-health.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root-owned", result.stderr)
        self.assertNotEqual(result.returncode, 77)
    def test_stale_or_missing_success_alerts_but_recent_success_does_not(self):
        marker = self.directory / "last-success"
        alert = self.commands / "alert"
        self.mock("alert", 'printf "%s\\n" "$1" >> "$ALERT_LOG"\n')
        self.mock("stat", 'printf "%s\\n" "$MOCK_MTIME"\n')
        check = ROOT / "check-backup-success.sh"
        self.environment["MOCK_MTIME"] = str(int(time.time()))
        self.assertNotEqual(self.run_script(check, marker, alert).returncode, 0)
        marker.touch()
        self.environment["MOCK_MTIME"] = str(int(time.time()) - 129601)
        self.assertNotEqual(self.run_script(check, marker, alert).returncode, 0)
        self.environment["MOCK_MTIME"] = str(int(time.time()))
        self.assertEqual(self.run_script(check, marker, alert).returncode, 0)
        self.environment["MOCK_MTIME"] = str(int(time.time()) + 3600)
        self.assertNotEqual(self.run_script(check, marker, alert).returncode, 0)
        self.assertEqual((self.directory / "alert.log").read_text().splitlines(), ["stale", "stale", "stale"])
if __name__ == "__main__":
    unittest.main()

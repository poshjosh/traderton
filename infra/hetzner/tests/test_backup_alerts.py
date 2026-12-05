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
    def prepare_job(self, env, region="eu-central-1"):
        self.install(env, "backup-job.sh", "backup-alert.sh")
        (self.directory / ".env.backup").write_text("ALERT_TO=ops@example.test\n")
        self.mock("sendmail", 'printf "%s\\n" "$*" >> "$ALERT_LOG"\ncat >> "$ALERT_LOG"\n')
        self.environment.update({"BACKUP_S3_URI": f"s3://bucket/traderton/{env}", "AWS_ACCESS_KEY_ID": "ak-secret",
                                 "AWS_SECRET_ACCESS_KEY": "sk-secret", "AWS_DEFAULT_REGION": region,
                                 "MOCK_TEMP_DIR": str(self.directory / "dump")})
        self.mock("mountpoint", "exit 0\n")
        self.mock("mktemp", 'mkdir -p "$MOCK_TEMP_DIR"; printf "%s\\n" "$MOCK_TEMP_DIR"\n')
    def mock_docker(self, calls, upload_exit=0, head_size=None, ids=None, pg_exit=0):
        """Stub docker: `ps` lists container ids per service, exec/cp produce non-empty files;
        `run` is the aws-cli image. `ids` maps service -> list of ids (default one each).
        head_size=None echoes the real local size of the object being verified."""
        size = 'wc -c < "$MOCK_TEMP_DIR/${key##*/}" | tr -d " "' if head_size is None else f"echo {head_size}"
        ids = ids or {"postgres": ["pg1"], "redis": ["rd1"]}
        ps_cases = "".join(f'  *"service={svc} "*) printf "%s\\n" {" ".join(found)};;\n' for svc, found in ids.items()
                           if found)
        self.mock("docker", f'''printf "docker %s\\n" "$*" >> "{calls}"
case "$1" in
  compose) echo "docker compose must not be used" >&2; exit 99;;
  ps) case " $* " in
{ps_cases}  esac; exit 0;;
  cp) printf rdb > "${{@: -1}}"; exit 0;;
  exec) case " $* " in
    *" pg_dump "*) [[ {pg_exit} == 0 ]] && printf dump; exit {pg_exit};;
  esac; exit 0;;
esac
case " $* " in
  *" s3 cp "*) exit {upload_exit};;
  *" head-object "*) key=""; prev=""; for arg in "$@"; do [[ "$prev" == --key ]] && key=$arg; prev=$arg; done; {size};;
esac
''')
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
                self.mock_docker(self.directory / "calls.log", upload_exit=1)
                self.assertNotEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
                self.assertEqual(self.run_script(self.directory / "backup-alert.sh", "failed").returncode, 0)
                self.assertIn(f"Traderton {env} backup failed", self.alert_log())
    def test_backup_job_uses_the_env_specific_env_file_and_uploads_to_the_env_prefix(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.prepare_job(env)
                calls = self.directory / "calls.log"
                self.mock_docker(calls)
                self.mock("touch", f'printf "touch %s\\n" "$*" >> "{calls}"\n')
                result = self.run_script(self.directory / "backup-job.sh")
                self.assertEqual(result.returncode, 0, result.stderr)
                text = calls.read_text()
                lines = text.splitlines()
                other = "production" if env == "staging" else "staging"
                self.assertEqual([line for line in lines if line.startswith("docker compose")], [])
                self.assertIn("docker ps -q --filter label=com.docker.compose.service=postgres --filter status=running", lines)
                self.assertIn("docker ps -q --filter label=com.docker.compose.service=redis --filter status=running", lines)
                self.assertIn("docker exec -i pg1 pg_dump -U traderton -d traderton -Fc", lines)
                self.assertIn("docker exec rd1 redis-cli --rdb /data/backup.rdb", lines)
                self.assertIn(f"docker cp rd1:/data/backup.rdb {self.directory / 'dump'}/redis.rdb", lines)
                pin = "amazon/aws-cli:2.32.29"
                runs = [line for line in lines if line.startswith("docker run")]
                uploads = [line for line in runs if " s3 cp " in line]
                self.assertEqual(len(uploads), 2)
                for name, line in zip(("postgres.dump", "redis.rdb"), uploads):
                    self.assertIn("--rm -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION", line)
                    self.assertIn(f"{self.directory / 'dump'}:/data:ro {pin} s3 cp /data/{name} ", line)
                    self.assertRegex(line, rf"s3://bucket/traderton/{env}/[^/ ]+/{name} --sse AES256")
                self.assertEqual(len([line for line in runs if " head-object " in line]), 2)
                self.assertNotIn(other, text)
                for secret in ("ak-secret", "sk-secret"):
                    self.assertNotIn(secret, text + result.stdout + result.stderr)
                self.assertEqual(lines[-1], "touch /srv/traderton/backup-last-success")
    def test_backup_job_keys_have_no_empty_segments_with_or_without_trailing_slash(self):
        for env in ENVS:
            for suffix in ("", "/"):
                with self.subTest(env=env, suffix=suffix):
                    self.setUp()
                    self.prepare_job(env)
                    self.environment["BACKUP_S3_URI"] = f"s3://bucket/traderton/{env}{suffix}"
                    calls = self.directory / "calls.log"
                    self.mock_docker(calls)
                    self.mock("touch", "exit 0\n")
                    self.mock("date", 'echo 20260101T000000Z\n')
                    self.assertEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
                    text = calls.read_text()
                    for name in ("postgres.dump", "redis.rdb"):
                        self.assertIn(f" s3 cp /data/{name} s3://bucket/traderton/{env}/20260101T000000Z/{name} --sse", text)
                        self.assertIn(f"--bucket bucket --key traderton/{env}/20260101T000000Z/{name} ", text)
                    self.assertNotIn("//2026", text)
    def test_backup_job_honours_the_configured_aws_cli_image(self):
        self.prepare_job("staging")
        self.environment["BACKUP_AWS_CLI_IMAGE"] = "example.test/aws-cli:9.9.9"
        self.mock_docker(self.directory / "calls.log")
        self.mock("touch", "exit 0\n")
        self.assertEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
        self.assertIn(":/data:ro example.test/aws-cli:9.9.9 s3 cp", (self.directory / "calls.log").read_text())
    def test_verification_or_upload_failure_never_touches_the_success_marker(self):
        cases = {"upload fails": dict(upload_exit=1), "remote object empty": dict(head_size=0),
                 "remote size differs": dict(head_size=1), "head-object unparsable": dict(head_size="None")}
        for env in ENVS:
            for name, kwargs in cases.items():
                with self.subTest(env=env, case=name):
                    self.setUp()
                    self.prepare_job(env)
                    calls = self.directory / "calls.log"
                    self.mock_docker(calls, **kwargs)
                    self.mock("touch", f'printf "touch %s\\n" "$*" >> "{calls}"\n')
                    result = self.run_script(self.directory / "backup-job.sh")
                    self.assertNotEqual(result.returncode, 0)
                    self.assertNotIn("backup-last-success", calls.read_text())
    def test_empty_local_dump_fails_before_any_upload(self):
        self.prepare_job("staging")
        calls = self.directory / "calls.log"
        self.mock_docker(calls)
        self.mock("docker", f'printf "docker %s\\n" "$*" >> "{calls}"\n[[ "$1" == ps ]] && echo abc\nexit 0\n')
        self.mock("touch", f'printf "touch %s\\n" "$*" >> "{calls}"\n')
        self.assertNotEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
        self.assertNotIn(" s3 ", calls.read_text())
        self.assertNotIn("backup-last-success", calls.read_text())
    def test_pg_dump_failure_means_no_upload_and_no_marker(self):
        self.prepare_job("staging")
        calls = self.directory / "calls.log"
        self.mock_docker(calls, pg_exit=1)
        self.mock("touch", f'printf "touch %s\\n" "$*" >> "{calls}"\n')
        self.assertNotEqual(self.run_script(self.directory / "backup-job.sh").returncode, 0)
        text = calls.read_text()
        self.assertNotIn(" s3 ", text)
        self.assertNotIn("backup-last-success", text)
    def test_zero_or_two_running_containers_fail_clearly_before_dumping(self):
        cases = {("postgres", 0): {"postgres": [], "redis": ["rd1"]}, ("postgres", 2): {"postgres": ["a", "b"], "redis": ["rd1"]},
                 ("redis", 0): {"postgres": ["pg1"], "redis": []}, ("redis", 2): {"postgres": ["pg1"], "redis": ["a", "b"]}}
        for (service, count), ids in cases.items():
            with self.subTest(service=service, count=count):
                self.setUp()
                self.prepare_job("staging")
                calls = self.directory / "calls.log"
                self.mock_docker(calls, ids=ids)
                self.mock("touch", f'printf "touch %s\\n" "$*" >> "{calls}"\n')
                result = self.run_script(self.directory / "backup-job.sh")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Expected exactly one running {service} container, found {count}", result.stderr)
                text = calls.read_text()
                self.assertNotIn("docker exec", text)
                self.assertNotIn(" s3 ", text)
                self.assertNotIn("backup-last-success", text)
    def test_backup_job_never_calls_docker_compose(self):
        self.assertNotRegex((ROOT / "backup-job.sh").read_text(), r"docker\s+compose")
    def test_job_requires_the_s3_settings(self):
        for key in ("BACKUP_S3_URI", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_DEFAULT_REGION"):
            with self.subTest(key=key):
                self.setUp()
                self.prepare_job("staging")
                del self.environment[key]
                self.mock("docker", "touch docker.ran\n")
                result = self.run_script(self.directory / "backup-job.sh")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(key, result.stderr)
                self.assertFalse((self.directory / "docker.ran").exists())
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
                        self.mock("sendmail", "touch sendmail.ran\n")
                        args = ("failed",) if script == "backup-alert.sh" else ()
                        result = self.run_script(self.directory / script, *args)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(any((self.directory / ran).exists()
                                             for ran in ("docker.ran", "sendmail.ran")))
                        if script != "backup-alert.sh":
                            self.assertIn(message, result.stderr)
    def write_deploy_fixture(self, env, backup_env=None, owner="0"):
        self.install(env)
        self.mock("id", "echo 0\n")
        self.mock("ufw", "exit 0\n")
        self.mock("docker", "exit 0\n")  # never reach a real docker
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
                "not root-owned": ("BACKUP_S3_URI=s3://x/traderton/%s\n" % env, "1000", "Provide root-owned .env.backup"),
                "no uri": ("AWS_DEFAULT_REGION=x\n", "0", "Missing BACKUP_S3_URI"),
                "other env repository": (f"BACKUP_S3_URI=s3://x/traderton/{other}\n", "0", f"references '{other}'"),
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
    def run_pull_deploy(self, env, pull_exit, backup_extra=""):
        self.setUp()
        self.write_deploy_fixture(env, f"BACKUP_S3_URI=s3://x/traderton/{env}\nAWS_SECRET_ACCESS_KEY=sk-secret\n{backup_extra}")
        for name in ("systemctl", "install"):
            self.mock(name, f'touch {name}.ran\n')
        self.mock("docker", f'printf "%s\\n" "$*" >> docker.log\n[[ "$1" == pull ]] && exit {pull_exit}\nexit 0\n')
        return self.run_script(self.directory / "deploy.sh", f"--confirm-{env}", "a" * 40)
    def test_deploy_pulls_the_pinned_aws_cli_image_before_installing_units(self):
        for env in ENVS:
            for extra, image in (("", "amazon/aws-cli:2.32.29"), ("BACKUP_AWS_CLI_IMAGE=example.test/aws-cli:9.9.9\n", "example.test/aws-cli:9.9.9")):
                with self.subTest(env=env, image=image):
                    result = self.run_pull_deploy(env, 0, extra)
                    self.assertEqual((self.directory / "docker.log").read_text().splitlines()[0], f"pull {image}")
                    self.assertNotIn("Could not pull", result.stderr)
                    self.assertNotIn("sk-secret", result.stdout + result.stderr)
    def test_deploy_hard_fails_on_aws_cli_pull_failure_before_any_unit_is_installed(self):
        for env in ENVS:
            with self.subTest(env=env):
                result = self.run_pull_deploy(env, 1)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Could not pull the backup aws-cli image 'amazon/aws-cli:2.32.29'", result.stderr)
                self.assertNotIn("sk-secret", result.stdout + result.stderr)
                self.assertFalse((self.directory / "systemctl.ran").exists())
                self.assertFalse((self.directory / "install.ran").exists())
                self.assertEqual((self.directory / "docker.log").read_text().splitlines(), ["pull amazon/aws-cli:2.32.29"])
    def test_deploy_accepts_the_matching_env_repository_past_the_backup_check(self):
        for env in ENVS:
            with self.subTest(env=env):
                self.setUp()
                self.write_deploy_fixture(env, f"BACKUP_S3_URI=s3://x/traderton/{env}\n")
                self.mock("docker", "exit 0\n")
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
        self.write_deploy_fixture("staging", "BACKUP_S3_URI=s3://x/traderton/staging\n", owner="1000")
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
    def assert_repository(self, env, repository):
        return subprocess.run(["bash", "-c", 'source "$1"; assert_backup_uri_for_env "$2" "$3"', "_",
                               str(ROOT / "backup-env.sh"), env, repository],
                              capture_output=True, text=True, check=False)
    def test_uri_must_be_s3_end_with_the_env_and_not_name_the_other_env(self):
        for env in ENVS:
            other = "production" if env == "staging" else "staging"
            accepted = (f"s3://bucket/traderton/{env}", f"s3://bucket/traderton/{env}/",
                        f"s3://bucket/traderton/{env.upper()}", f"s3://Bucket/Traderton/{env}")
            rejected = {
                "other env": f"s3://bucket/traderton/{other}",
                "other env uppercase": f"s3://bucket/traderton/{other.upper()}/",
                "no env suffix": "s3://bucket/traderton",
                "env not last": f"s3://bucket/{env}/traderton",
                "suffix is only a substring": f"s3://bucket/traderton/my-{env}",
                "other env earlier in path": f"s3://bucket/{other}/traderton/{env}",
                "other env as bucket": f"s3://{other}/traderton/{env}",
                "https scheme": f"https://bucket.s3.amazonaws.com/traderton/{env}",
                "colon scheme": f"s3:https://h.test/bucket/traderton/{env}",
                "no bucket": f"s3://{env}",
                "uppercase scheme": f"S3://bucket/traderton/{env}",
                "empty bucket": f"s3:///{env}",
                "empty bucket with prefix": f"s3:///traderton/{env}",
                "two trailing slashes": f"s3://bucket/traderton/{env}//",
                "three trailing slashes": f"s3://bucket/traderton/{env}///",
                "empty middle segment": f"s3://bucket//traderton/{env}",
                "empty segment before env": f"s3://bucket/traderton//{env}",
                "empty": "",
            }
            for uri in accepted:
                with self.subTest(env=env, accepted=uri):
                    result = self.assert_repository(env, uri)
                    self.assertEqual(result.returncode, 0, result.stderr)
            for name, uri in rejected.items():
                with self.subTest(env=env, rejected=name):
                    result = self.assert_repository(env, uri)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("BACKUP_S3_URI", result.stderr)
                    if uri:
                        self.assertNotIn(uri, result.stderr)
    def test_unknown_env_is_rejected_by_the_uri_assertion(self):
        self.assertNotEqual(self.assert_repository("dev", "s3://x/traderton/dev").returncode, 0)
    def test_deploy_and_run_time_read_the_uri_the_same_way(self):
        # A later reassignment wins when the file is sourced; sed would see the first line.
        env_file = self.directory / ".env.backup"
        env_file.write_text("BACKUP_S3_URI=s3://x/traderton/production\nBACKUP_S3_URI=s3://x/traderton/staging\n")
        result = subprocess.run(["bash", "-c", 'source "$1"; read_backup_s3_uri "$2"', "_",
                                 str(ROOT / "backup-env.sh"), str(env_file)], capture_output=True, text=True, check=False)
        self.assertEqual(result.stdout, "s3://x/traderton/staging")
    def run_backup(self, env, repository):
        self.setUp()
        self.install(env, "backup.sh")
        (self.directory / ".env.backup").write_text(
            f"BACKUP_S3_URI={repository}\nAWS_ACCESS_KEY_ID=ak-secret\nAWS_SECRET_ACCESS_KEY=sk-secret\nAWS_DEFAULT_REGION=eu-central-1\n")
        self.mock("id", "printf '0\\n'\n")
        # backup-job.sh is a stub that records it ran.
        (self.directory / "backup-job.sh").write_text("touch job.ran\n")
        return self.run_script(self.directory / "backup.sh")

    def test_backup_run_refuses_a_repository_for_the_wrong_env_before_the_job(self):
        for env in ENVS:
            other = "production" if env == "staging" else "staging"
            for repository in (f"s3://x/traderton/{other}", "s3:x/traderton", f"s3://x/traderton/{env}-old"):
                with self.subTest(env=env, repository=repository):
                    result = self.run_backup(env, repository)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("BACKUP_S3_URI", result.stderr)
                    for secret in ("ak-secret", "sk-secret", repository):
                        self.assertNotIn(secret, result.stderr + result.stdout)
                    self.assertFalse((self.directory / "job.ran").exists())

    def test_backup_run_starts_the_job_for_the_matching_env_repository(self):
        for env in ENVS:
            with self.subTest(env=env):
                result = self.run_backup(env, f"s3://x/traderton/{env}/")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue((self.directory / "job.ran").exists())

    def test_alert_without_backup_env_script_logs_and_exits_1(self):
        self.install("production")
        shutil.copy(ROOT / "backup-alert.sh", self.directory / "backup-alert.sh")
        (self.directory / "backup-env.sh").unlink()
        result = self.run_script(self.directory / "backup-alert.sh", "failed")
        self.assertEqual(result.returncode, 1)
        self.assertIn("backup-env.sh is missing", self.alert_log())

if __name__ == "__main__":
    unittest.main()

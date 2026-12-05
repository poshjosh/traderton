import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
TEMPLATE = (ROOT / "cloud-init.sh.tftpl").read_text()


class FirewallProxyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.commands = self.directory / "bin"
        self.commands.mkdir()
        import os
        self.environment = {**os.environ, "PATH": f"{self.commands}:{os.environ['PATH']}",
                            "HOME": str(self.directory)}

    def mock(self, name, body):
        path = self.commands / name
        path.write_text("#!/usr/bin/env bash\n" + body)
        path.chmod(0o700)

    def install_deploy_script(self, backup_repository="s3://backup.test/traderton/staging"):
        """Write a copy of deploy-on-host.sh whose host paths point into the temp dir."""
        etc = self.directory / "etc"
        etc.mkdir(exist_ok=True)
        (etc / "host-marker").touch()
        systemd = self.directory / "systemd"
        systemd.mkdir(exist_ok=True)
        deploy = (ROOT / "deploy-on-host.sh").read_text().replace(
            "/etc/traderton-${env}/", f"{etc}/").replace(
            "/etc/systemd/system", str(systemd))
        (self.directory / "deploy.sh").write_text(deploy)
        (self.directory / ".env.backup").write_text(f"BACKUP_S3_URI={backup_repository}\n")
        (self.directory / "Caddyfile.staging").write_text("")
        # Never reach a real docker (the deploy pulls the aws-cli image); tests may re-mock it.
        self.mock("docker", "exit 0\n")
        # Only the sourced helper functions are used here, not host resolution.
        shutil.copy(ROOT / "backup-env.sh", self.directory / "backup-env.sh")
        for name in ("traderton-data.service", "traderton-backup.service", "traderton-backup-alert.service",
                     "traderton-backup.timer", "traderton-backup-health.service", "traderton-backup-health.timer"):
            shutil.copy(ROOT / name, self.directory / name)
        for name in ("backup.sh", "backup-job.sh", "backup-alert.sh", "backup-health.sh", "check-backup-success.sh"):
            (self.directory / name).touch()

    def test_cloud_init_uses_ufw_matching_herobids_convention(self):
        self.assertIn("ufw default deny incoming", TEMPLATE)
        self.assertIn("ufw default allow outgoing", TEMPLATE)
        self.assertIn("ufw allow 22/tcp", TEMPLATE)
        # TLS model: Caddy terminates on 80/443; the boundary is internal-only.
        self.assertIn("ufw allow 80/tcp", TEMPLATE)
        self.assertIn("ufw allow 443/tcp", TEMPLATE)
        self.assertIn("ufw --force enable", TEMPLATE)
        # The old DOCKER-USER iptables chain must not remain.
        self.assertNotIn("TRADERTON_BOUNDARY", TEMPLATE)
        self.assertNotIn("iptables", TEMPLATE)
        self.assertNotIn("DOCKER-USER", TEMPLATE)

    def test_deploy_requires_ufw_80_443_allow(self):
        deploy = (ROOT / "deploy-on-host.sh").read_text()
        self.assertIn("ufw status", deploy)
        self.assertIn('UFW ${port}/tcp allow is absent', deploy)
        self.assertIn("for port in 80 443", deploy)

    def test_site_proxy_denies_exact_execution_paths(self):
        caddyfile = (ROOT / "Caddyfile.staging").read_text()
        paths = set([p for p in caddyfile.split("@execution path ", 1)[1].split("\n")[0].split()])
        for path in ("/internal", "/internal/secret", "/health", "/health/ready"):
            self.assertTrue(any(path == pattern or
                                (pattern.endswith("/*") and path.startswith(pattern[:-1]))
                                for pattern in paths), path)
        self.assertIn("respond @execution 404", caddyfile)
        self.assertIn("reverse_proxy boundary:8080", caddyfile)

    def test_deploy_stops_before_mount_when_ufw_80_443_missing(self):
        marker = self.directory / "host-marker"
        marker.touch()
        mount = self.directory / "mount-data.sh"
        mount.write_text("#!/bin/bash\ntouch mounted\n")
        mount.chmod(0o700)
        sha = "a" * 40
        (self.directory / ".env.staging").write_text(
            "POSTGRES_PASSWORD=fixture\n"
            "REDIS_URL=redis://fixture\nBOUNDARY_CONSUMER_ID=fixture\n"
            "BOUNDARY_KEY_ID=fixture\nBOUNDARY_SIGNING_SECRET=fixture\n"
            f"CREDENTIAL_ENCRYPTION_KEY={'e' * 64}\n"
            "GHCR_USERNAME=fixture\nGHCR_TOKEN=fixture\n")
        self.install_deploy_script()
        for command, body in {
            "hostname": "echo traderton-staging\n",
            "id": "echo 0\n",
            "stat": "if [[ \"$2\" == %a ]]; then echo 600; else echo 0; fi\n",
            # ufw returns nothing -> allows absent -> fail before mount
            "ufw": "exit 0\n",
        }.items():
            self.mock(command, body)
        result = subprocess.run(["bash", str(self.directory / "deploy.sh"), "--confirm-staging", sha],
                                cwd=self.directory, env=self.environment, capture_output=True, text=True,
                                check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("80/tcp allow is absent", result.stderr)
        self.assertFalse((self.directory / "mounted").exists())

    def test_failed_readiness_records_non_success_release(self):
        marker = self.directory / "host-marker"
        marker.touch()
        mount = self.directory / "mount-data.sh"
        mount.write_text("#!/bin/bash\nexit 0\n")
        mount.chmod(0o700)
        sha = "a" * 40
        (self.directory / ".env.staging").write_text(
            "POSTGRES_PASSWORD=fixture\n"
            "REDIS_URL=redis://fixture\nBOUNDARY_CONSUMER_ID=fixture\n"
            "BOUNDARY_KEY_ID=fixture\nBOUNDARY_SIGNING_SECRET=fixture\n"
            f"CREDENTIAL_ENCRYPTION_KEY={'e' * 64}\n"
            "GHCR_USERNAME=fixture\nGHCR_TOKEN=fixture\n")
        self.install_deploy_script()
        self.mock("docker", "for a in \"$@\"; do [[ \"$a\" == exec ]] && exit 1; done\nexit 0\n")
        for command, body in {
            "hostname": "echo traderton-staging\n",
            "id": "echo 0\n",
            "stat": "if [[ \"$2\" == %a ]]; then echo 600; else echo 0; fi\n",
            "ufw": "printf '22/tcp\\tALLOW\\n80/tcp\\tALLOW\\n443/tcp\\tALLOW\\n'\n",
            "install": "exit 0\n",
            "systemctl": "exit 0\n",
            "sleep": "exit 0\n",
        }.items():
            self.mock(command, body)
        result = subprocess.run(["bash", str(self.directory / "deploy.sh"), "--confirm-staging", sha],
                                cwd=self.directory, env=self.environment, capture_output=True, text=True,
                                check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.directory / "etc" / "release-sha").read_text().strip(), "failed")
        self.assertEqual((self.directory / "etc" / "image-digest").read_text().strip(), "failed")
        # A failed deploy must say so explicitly, never exit silently.
        self.assertIn("Boundary did not become ready", result.stderr)
        self.assertNotIn("on-host deploy complete", result.stdout)

    def test_successful_deploy_prints_completion_banner(self):
        marker = self.directory / "host-marker"
        marker.touch()
        mount = self.directory / "mount-data.sh"
        mount.write_text("#!/bin/bash\nexit 0\n")
        mount.chmod(0o700)
        sha = "a" * 40
        (self.directory / ".env.staging").write_text(
            "POSTGRES_PASSWORD=fixture\n"
            "REDIS_URL=redis://fixture\nBOUNDARY_CONSUMER_ID=fixture\n"
            "BOUNDARY_KEY_ID=fixture\nBOUNDARY_SIGNING_SECRET=fixture\n"
            f"CREDENTIAL_ENCRYPTION_KEY={'e' * 64}\n"
            "GHCR_USERNAME=fixture\nGHCR_TOKEN=fixture\n")
        self.install_deploy_script()
        # docker exits 0 for everything, including the readiness `exec`, so the
        # boundary is observed ready on the first attempt.
        self.mock("docker", "exit 0\n")
        for command, body in {
            "hostname": "echo traderton-staging\n",
            "id": "echo 0\n",
            "stat": "if [[ \"$2\" == %a ]]; then echo 600; else echo 0; fi\n",
            "ufw": "printf '22/tcp\\tALLOW\\n80/tcp\\tALLOW\\n443/tcp\\tALLOW\\n'\n",
            "install": "exit 0\n",
            "systemctl": "exit 0\n",
            "sleep": "exit 0\n",
        }.items():
            self.mock(command, body)
        result = subprocess.run(["bash", str(self.directory / "deploy.sh"), "--confirm-staging", sha],
                                cwd=self.directory, env=self.environment, capture_output=True, text=True,
                                check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("on-host deploy complete", result.stdout)
        self.assertEqual((self.directory / "etc" / "release-sha").read_text().strip(), sha)


    def prepare_render_deploy(self):
        """Full deploy fixture with the REAL install/mktemp (only systemd/docker are mocked)."""
        (self.directory / "host-marker").touch()
        mount = self.directory / "mount-data.sh"
        mount.write_text("#!/bin/bash\nexit 0\n")
        (self.directory / ".env.staging").write_text(
            "POSTGRES_PASSWORD=fixture\nREDIS_URL=redis://fixture\nBOUNDARY_CONSUMER_ID=fixture\n"
            "BOUNDARY_KEY_ID=fixture\nBOUNDARY_SIGNING_SECRET=fixture\n"
            f"CREDENTIAL_ENCRYPTION_KEY={'e' * 64}\nGHCR_USERNAME=fixture\nGHCR_TOKEN=fixture\n")
        self.install_deploy_script()
        shutil.copy(ROOT / "docker-data.conf", self.directory / "docker-data.conf")
        self.mock("docker", "exit 0\n")
        for command, body in {
            "hostname": "echo traderton-staging\n", "id": "echo 0\n",
            "stat": "if [[ \"$2\" == %a ]]; then echo 600; else echo 0; fi\n",
            "ufw": "printf '80/tcp\\tALLOW\\n443/tcp\\tALLOW\\n'\n",
            "systemctl": "exit 0\n", "sleep": "exit 0\n",
        }.items():
            self.mock(command, body)

    def run_render_deploy(self):
        return subprocess.run(["bash", str(self.directory / "deploy.sh"), "--confirm-staging", "a" * 40],
                              cwd=self.directory, env=self.environment, capture_output=True, text=True, check=False)

    def test_unusable_unit_source_aborts_deploy_and_leaves_installed_unit_untouched(self):
        for case in ("missing", "empty"):
            with self.subTest(source=case):
                self.setUp()
                self.prepare_render_deploy()
                installed = self.directory / "systemd" / "traderton-data.service"
                installed.write_text("EXISTING UNIT\n")
                source = self.directory / "traderton-data.service"
                if case == "missing":
                    source.unlink()
                else:
                    source.write_text("")
                result = self.run_render_deploy()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("missing or empty", result.stderr)
                self.assertEqual(installed.read_text(), "EXISTING UNIT\n")
                self.assertFalse((self.directory / "etc" / "release-sha").exists())

    def test_render_installs_every_unit_for_the_env_with_mode_0644(self):
        self.prepare_render_deploy()
        result = self.run_render_deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        installed = self.directory / "systemd"
        for unit in ("traderton-data.service", "traderton-backup.service", "traderton-backup-alert.service",
                     "traderton-backup.timer", "traderton-backup-health.service", "traderton-backup-health.timer"):
            text = (installed / unit).read_text()
            self.assertNotIn("@ENV@", text, unit)
            self.assertEqual((installed / unit).stat().st_mode & 0o777, 0o644, unit)
        self.assertIn("/opt/traderton/staging/", (installed / "traderton-backup.service").read_text())

    def test_deploy_rejects_repositories_not_ending_in_the_env_before_rendering(self):
        for repository in ("https://backup.test/traderton/staging", "s3://backup.test/traderton/staging-old",
                           "s3://backup.test/traderton/production"):
            with self.subTest(repository=repository):
                self.setUp()
                self.prepare_render_deploy()
                (self.directory / ".env.backup").write_text(f"BACKUP_S3_URI={repository}\n")
                result = self.run_render_deploy()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("BACKUP_S3_URI", result.stderr)
                self.assertNotIn(repository, result.stderr)
                self.assertEqual(list((self.directory / "systemd").glob("*")), [])

if __name__ == "__main__":
    unittest.main()
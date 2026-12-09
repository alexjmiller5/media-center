import unittest
from pathlib import Path


class WorkflowTests(unittest.TestCase):
    def test_workflow_dispatch_encrypts_only_artifact_and_always_cleans_plaintext(self):
        import json
        import subprocess

        workflow = Path(__file__).parents[1] / ".github/workflows/build-ios.yml"
        parsed = json.loads(
            subprocess.check_output(
                [
                    "ruby",
                    "-rjson",
                    "-ryaml",
                    "-e",
                    "puts JSON.generate(YAML.load_file(ARGV[0]))",
                    str(workflow),
                ]
            )
        )
        triggers = parsed.get("on", parsed.get("true"))
        self.assertEqual(set(triggers), {"workflow_dispatch"})
        self.assertTrue(triggers["workflow_dispatch"]["inputs"]["artifact_recipient"]["required"])
        steps = parsed["jobs"]["signed-ipa"]["steps"]
        uploads = [s for s in steps if s.get("uses", "").startswith("actions/upload-artifact@")]
        self.assertEqual(len(uploads), 1)
        self.assertTrue(uploads[0]["with"]["path"].endswith("/App.ipa.age"))
        self.assertNotIn("*", uploads[0]["with"]["path"])
        self.assertEqual(uploads[0]["with"]["retention-days"], 1)
        encrypt = next(s for s in steps if s.get("name") == "Encrypt IPA")
        self.assertIn("age --encrypt", encrypt["run"])
        self.assertNotIn("${{ inputs.", encrypt["run"])
        cleanup = next(s for s in steps if s.get("name") == "Remove plaintext IPA")
        self.assertEqual(cleanup["if"], "always()")
        self.assertIn("unlink", cleanup["run"])

        secrets = next(
            s for s in steps if s.get("uses", "").startswith("1password/load-secrets-action@")
        )
        refs = secrets["env"]
        self.assertNotIn(
            "IOS_PROFILE_BASE64", refs, "the app-specific profile comes from App Store Connect"
        )
        self.assertFalse(any("Wildcard" in str(v) for v in refs.values()))
        self.assertEqual(refs["IOS_DEVICE_ID"], "op://Media Center/Media Center ENV/IOS_DEVICE_ID")
        download = next(s for s in steps if s.get("name") == "Download app-specific Ad Hoc profile")
        self.assertEqual(download["env"]["PROFILE_ID"], "${{ vars.IOS_PROVISIONING_PROFILE_ID }}")
        self.assertIn("IOS_APP_ADHOC", download["run"])
        self.assertIn("::add-mask::", download["run"])
        names = [s.get("name") for s in steps]
        self.assertLess(names.index("Stamp identifiable build"), names.index("Archive and verify"))
        self.assertLess(
            names.index("Archive and verify"), names.index("Verify exported build identity")
        )
        self.assertLess(names.index("Verify exported build identity"), names.index("Encrypt IPA"))

    def test_completed_ui_cancellation_handles_darwin_stale_group(self):
        from unittest.mock import patch

        # Darwin may return EPERM for the process group after its leader was reaped.
        # Exercise the real shell cancellation and child-reaping assertions under it.
        with patch("os.killpg", side_effect=PermissionError("stale process group")):
            self.test_native_ui_failure_preserves_logs_and_leaves_cleanup_time()

    def test_native_ui_failure_preserves_logs_and_leaves_cleanup_time(self):
        import json
        import os
        import subprocess
        import tempfile

        workflow = Path(__file__).parents[1] / ".github/workflows/native-check.yml"
        parsed = json.loads(
            subprocess.check_output(
                [
                    "ruby",
                    "-rjson",
                    "-ryaml",
                    "-e",
                    "puts JSON.generate(YAML.load_file(ARGV[0]))",
                    str(workflow),
                ]
            )
        )
        job = parsed["jobs"]["apps"]
        normal = next(
            s for s in job["steps"] if s.get("name") == "Exercise iPhone synthetic interactions"
        )
        large = next(
            s for s in job["steps"] if s.get("name") == "Capture largest Dynamic Type layouts"
        )
        upload = next(
            s for s in job["steps"] if s.get("uses", "").startswith("actions/upload-artifact@")
        )
        self.assertGreaterEqual(
            job["timeout-minutes"], normal["timeout-minutes"] + large["timeout-minutes"] + 5
        )
        self.assertEqual(upload["if"], "always() && github.event_name == 'workflow_dispatch'")
        self.assertIn("/*.log", upload["with"]["path"])
        self.assertEqual(normal["shell"], "bash")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            command = root / "xcodebuild"
            command.write_text("#!/bin/bash\nprintf 'synthetic UI failure\\n' >&2\nexit 65\n")
            command.chmod(0o700)
            result = subprocess.run(
                ["bash", "-e", "-o", "pipefail", "-c", normal["run"]],
                env={
                    **os.environ,
                    "PATH": directory + os.pathsep + os.environ["PATH"],
                    "RUNNER_TEMP": directory,
                    "MEDIA_TEST_DEVICE": "synthetic",
                },
                capture_output=True,
            )
            self.assertEqual(result.returncode, 65)
            self.assertIn("synthetic UI failure", (root / "iphone-normal.log").read_text())

            # A canceled UI step must stop its own xcodebuild before another stage starts.
            import signal
            import time

            command.write_text("#!/bin/bash\nexec sleep 30\n")
            pid_file = root / "iphone-normal.pid"
            pid_file.unlink(missing_ok=True)
            log_file = root / "iphone-normal.log"
            log_file.unlink()
            process = subprocess.Popen(
                ["bash", "-e", "-o", "pipefail", "-c", normal["run"]],
                env={
                    **os.environ,
                    "PATH": directory + os.pathsep + os.environ["PATH"],
                    "RUNNER_TEMP": directory,
                    "MEDIA_TEST_DEVICE": "synthetic",
                },
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            try:
                for _ in range(100):
                    if pid_file.exists() and log_file.exists():
                        break
                    time.sleep(0.01)
                self.assertTrue(
                    pid_file.exists(), "The UI stage must retain its owned child identity"
                )
                # The process-substitution logger can start after the shell writes the PID.
                self.assertTrue(log_file.exists(), "The cancellation logger must be ready")
                child = int(pid_file.read_text())
                process.send_signal(signal.SIGTERM)
                self.assertEqual(process.wait(timeout=5), 143)
                with self.assertRaises(ProcessLookupError):
                    os.kill(child, 0)
            finally:
                if process.poll() is None:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                process.wait()


if __name__ == "__main__":
    unittest.main()

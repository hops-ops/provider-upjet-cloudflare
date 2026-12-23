"""Failure paths that should never require a live Cloudflare account."""

import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

suite = runpy.run_path(str(Path(__file__).with_name("resources-e2e.py")))
Suite = suite["Suite"]


class LifecycleTests(unittest.TestCase):
    def setUp(self):
        self.client = Suite.__new__(Suite)
        self.client.cleanups = []
        self.client.apply = Mock()
        self.client.ready = Mock()
        self.client.remote_id = Mock(return_value="tunnel-id")
        self.client.delete = Mock(side_effect=RuntimeError("finalizer timeout"))
        self.client.api = Mock()

    def test_tunnel_fallback_preserves_failure(self):
        for ready in (True, False):
            with self.subTest(ready=ready):
                client = self.client
                client.ready.side_effect = None if ready else RuntimeError("readiness timeout")
                client.tunnel_deleted = Mock(side_effect=[False, True])
                client.api.reset_mock()
                with self.assertRaisesRegex(RuntimeError, "finalizer timeout") as raised, client.fixture():
                    client.managed(
                        suite["render"]("private/tunnel", namespace="run", account="account"),
                        remote=lambda uid: f"/accounts/account/cfd_tunnel/{uid}",
                    )
                if not ready:
                    self.assertIn("readiness timeout", str(raised.exception))
                client.api.assert_called_once_with(
                    "/accounts/account/cfd_tunnel/tunnel-id", method="DELETE", expected=(200, 202, 204, 404)
                )
                self.assertEqual(client.tunnel_deleted.call_count, 2)

    def test_no_id_still_requests_kubernetes_deletion(self):
        client = self.client
        client.ready.side_effect = RuntimeError("readiness timeout")
        client.remote_id.side_effect = RuntimeError("missing ID")
        with self.assertRaisesRegex(RuntimeError, "readiness timeout"), client.fixture():
            client.managed(
                suite["render"]("kv/namespace", namespace="run", account="account"),
                remote=lambda uid: f"/accounts/account/storage/kv/namespaces/{uid}",
            )
        client.delete.assert_called_once()
        client.api.assert_not_called()

    @patch("subprocess.run")
    def test_partial_unauthenticated_success_fails_immediately(self, curl):
        curl.return_value = Mock(stdout="200", returncode=18)
        with self.assertRaisesRegex(RuntimeError, "HTTP 200"):
            suite["expect_public"]("denied", "https://example.test", deny_access=True, expected=(403,))
        curl.assert_called_once()


class RolloutTests(unittest.TestCase):
    def probe(self, *samples):
        # Drive the real probe with deterministic edge responses and time.
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "samples").write_text("\n".join(samples) + "\n")
            (work / "upgrade-finished").touch()
            probe = Path(__file__).with_name("rollout-probe.sh")
            return subprocess.run(
                [
                    "bash",
                    "-c",
                    """
                    work=$2
                    curl() {
                        local status body
                        read -r status body < "$work/samples" || return 1
                        tail -n +2 "$work/samples" > "$work/remaining"
                        mv "$work/remaining" "$work/samples"
                        printf '%s' "$body" > "$work/probe-body"
                        echo 'cf-ray: test' > "$work/probe-headers"
                        printf '%s' "$status"
                    }
                    sleep() { SECONDS=$((SECONDS + 5)); }
                    source "$1" https://example.test "$work"
                    """,
                    "bash",
                    str(probe),
                    str(work),
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )

    def test_rollout_records_transient_errors_and_recovers(self):
        result = self.probe("500 error", "404 error", "200 module-v1", *["200 module-v2"] * 3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 failed samples", result.stdout)
        self.assertIn("observed interruption 10s", result.stdout)

    def test_rollout_rejects_sustained_outage(self):
        result = self.probe(*["500 error"] * 7, *["200 module-v2"] * 3)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("interruption budget", result.stderr)

    def test_rollout_rejects_invalid_success(self):
        result = self.probe("200 unexpected")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unexpected response", result.stderr)

    def test_rollout_must_converge_to_new_version(self):
        result = self.probe(*["200 module-v1"] * 25)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not stabilize", result.stderr)


if __name__ == "__main__":
    unittest.main()

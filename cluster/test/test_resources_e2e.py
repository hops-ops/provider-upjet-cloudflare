"""Failure paths that should never require a live Cloudflare account."""

import runpy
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


if __name__ == "__main__":
    unittest.main()

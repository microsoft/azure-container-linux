#!/usr/bin/env python3
"""Exercise the SDK's Portage fetch policy against loopback HTTP fixtures."""

import hashlib
import os
import shlex
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from portage.checksum import verify_all
from portage.util import getconfig, varexpand


ROOT = Path(__file__).resolve().parents[1]
POLICY = ROOT / "sdk_lib" / "portage-fetch.conf"
PAYLOAD = b"Manifest-verified SDK distfile\n".ljust(4096, b"\n") * 66
DIGESTS = {
    "size": len(PAYLOAD),
    "SHA512": hashlib.sha512(PAYLOAD).hexdigest(),
    "BLAKE2B": hashlib.blake2b(PAYLOAD).hexdigest(),
}


class DistfileHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path, self.headers.get("Range")))
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/distfile")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        index = min(len(self.server.requests) - 1, len(self.server.responses) - 1)
        status = self.server.responses[index]
        payload = self.server.payload if status == 200 else b"HTTP fixture error\n"
        self.send_response(status)
        self.send_header("Content-Length", str(len(payload)))
        for name, value in self.server.response_headers.items():
            self.send_header(name, value)
        self.end_headers()
        if self.path == "/stall-once" and index == 0:
            self.server.release_stall.wait(90)
            return
        if self.path == "/stream":
            for offset in range(0, len(payload), 4096):
                self.wfile.write(payload[offset : offset + 4096])
                self.wfile.flush()
                if offset + 4096 < len(payload):
                    time.sleep(1)
            return
        self.wfile.write(payload)

    def log_message(self, format, *args):
        pass


class PortageFetchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), DistfileHandler)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="sdk portage fetch ")
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.target = self.directory / "distfile with spaces.tar.gz"
        self.server.requests = []
        self.server.responses = [200]
        self.server.response_headers = {}
        self.server.payload = PAYLOAD
        self.server.release_stall = threading.Event()
        self.addCleanup(self.server.release_stall.set)
        user_config = self.directory / "make.conf.user"
        user_config.write_text("EXISTING_SETTING=retained\n" + POLICY.read_text())
        config = self.directory / "make.conf"
        config.write_text(
            'DISTDIR="/not-the-fetch-directory"\n'
            'FETCHCOMMAND="/unchanged-default-fetcher"\n'
            'RESUMECOMMAND="/unchanged-default-resumer"\n'
            f'source "{user_config}"\n'
        )
        self.settings = getconfig(str(config), allow_sourcing=True)

    def command(self, variable="FETCHCOMMAND_HTTP", path="/distfile"):
        variables = {
            "DISTDIR": str(self.directory),
            "FILE": self.target.name,
            "URI": f"http://127.0.0.1:{self.server.server_port}{path}",
        }
        return shlex.split(varexpand(self.settings[variable], mydict=variables))

    def fetch(self, variable="FETCHCOMMAND_HTTP", path="/distfile", timeout=245):
        return subprocess.run(
            self.command(variable, path),
            env={
                **os.environ,
                "NO_PROXY": "127.0.0.1",
                "no_proxy": "127.0.0.1",
                "CURL_HOME": str(self.directory),
            },
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )

    def assert_verified(self):
        valid, reason = verify_all(str(self.target), DIGESTS)
        self.assertTrue(valid, reason)
        self.assertEqual(self.target.read_bytes(), PAYLOAD)

    def test_policy_is_http_only_with_bounded_retries_and_stall_detection(self):
        self.assertEqual(self.settings["FETCHCOMMAND"], "/unchanged-default-fetcher")
        self.assertEqual(self.settings["RESUMECOMMAND"], "/unchanged-default-resumer")
        command = self.command()
        for option, expected in (
            ("--connect-timeout", "20"),
            ("--speed-limit", "1024"),
            ("--speed-time", "60"),
            ("--retry", "6"),
            ("--retry-max-time", "180"),
        ):
            self.assertEqual(command[command.index(option) + 1], expected)
        for option in ("--max-time", "--retry-all-errors", "--insecure", "-k"):
            self.assertNotIn(option, command)
        for variable in (
            "FETCHCOMMAND_HTTP",
            "FETCHCOMMAND_HTTPS",
            "RESUMECOMMAND_HTTP",
            "RESUMECOMMAND_HTTPS",
        ):
            self.assertEqual(self.settings[variable], self.settings["FETCHCOMMAND_HTTP"])
            self.assertIn("${DISTDIR}/${FILE}", self.settings[variable])
        self.assertEqual(self.settings["EXISTING_SETTING"], "retained")

    def test_success_preserves_bytes_and_reports_endpoint_on_stderr(self):
        result = self.fetch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assert_verified()
        self.assertEqual(len(self.server.requests), 1)
        self.assertRegex(
            result.stderr,
            r"SDK distfile fetch: HTTP 200; remote 127\.0\.0\.1; redirects 0; transfer [0-9.]+s",
        )

    def test_transient_http_errors_are_retried(self):
        for status in (408, 429, 500, 502, 503, 504):
            with self.subTest(status=status):
                self.server.requests = []
                self.server.responses = [status, 200]
                result = self.fetch()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(len(self.server.requests), 2)
                self.assert_verified()

    def test_permanent_http_errors_do_not_delay_mirror_fallback(self):
        for status in (401, 403, 404):
            with self.subTest(status=status):
                self.server.requests = []
                self.server.responses = [status]
                result = self.fetch(timeout=5)
                self.assertEqual(result.returncode, 22, result.stderr)
                self.assertEqual(len(self.server.requests), 1)
                self.assertIn(f"HTTP {status}; remote 127.0.0.1", result.stderr)

    def test_progressing_download_can_take_longer_than_sixty_seconds(self):
        start = time.monotonic()
        result = self.fetch(path="/stream", timeout=100)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertGreaterEqual(time.monotonic() - start, 60)
        self.assertEqual(len(self.server.requests), 1)
        self.assert_verified()

    def test_stalled_transfer_is_retried(self):
        self.server.responses = [200, 200]
        start = time.monotonic()
        result = self.fetch(path="/stall-once", timeout=100)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertGreaterEqual(time.monotonic() - start, 60)
        self.assertEqual(len(self.server.requests), 2)
        self.assert_verified()

    def test_persistent_504_exhausts_seven_attempts_with_backoff(self):
        self.server.responses = [504]
        start = time.monotonic()
        result = self.fetch()
        elapsed = time.monotonic() - start
        self.assertEqual(result.returncode, 22, result.stderr)
        self.assertEqual(len(self.server.requests), 7)
        self.assertGreaterEqual(elapsed, 60)
        self.assertLess(elapsed, 245)
        self.assertIn("HTTP 504; remote 127.0.0.1", result.stderr)

    def test_retry_after_cannot_exceed_retry_budget(self):
        self.server.responses = [503]
        self.server.response_headers = {"Retry-After": "3600"}
        result = self.fetch(timeout=5)
        self.assertEqual(result.returncode, 22, result.stderr)
        self.assertEqual(len(self.server.requests), 1)

    def test_redirect_is_followed_and_reported(self):
        result = self.fetch(path="/redirect")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([path for path, _ in self.server.requests], ["/redirect", "/distfile"])
        self.assertIn("redirects 1;", result.stderr)
        self.assert_verified()

    def test_resume_restarts_without_appending_or_range_requests(self):
        for variable in ("RESUMECOMMAND_HTTP", "RESUMECOMMAND_HTTPS"):
            with self.subTest(variable=variable):
                self.server.requests = []
                self.target.write_bytes(b"stale partial content")
                result = self.fetch(variable)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.server.requests, [("/distfile", None)])
                self.assert_verified()

    def test_successful_http_response_cannot_bypass_manifest_verification(self):
        self.server.payload = b"X" + PAYLOAD[1:]
        result = self.fetch()
        self.assertEqual(result.returncode, 0, result.stderr)
        valid, _ = verify_all(str(self.target), DIGESTS)
        self.assertFalse(valid)
        self.assertEqual(len(self.server.requests), 1)

    def test_sdk_installs_policy_before_updating_chroot(self):
        dockerfile = (ROOT / "sdk_lib" / "Dockerfile.sdk-update").read_text()
        install = dockerfile.index("cat /mnt/host/source/src/scripts/sdk_lib/portage-fetch.conf")
        test = dockerfile.index("python3 /mnt/host/source/src/scripts/sdk_lib/test_portage_fetch.py")
        update = dockerfile.index("RUN /home/sdk/sdk_entry.sh ./update_chroot")
        self.assertLess(install, test)
        self.assertLess(test, update)
        self.assertIn('source "/etc/portage/make.conf.user"', (ROOT / "update_chroot").read_text())


if __name__ == "__main__":
    unittest.main()

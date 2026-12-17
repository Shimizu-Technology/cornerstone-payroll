"""Tests for stub_session.py's containment, through the paths test/acceptance.py
uses (Phase.api, Phase.download, Phase.kiosk), with no network: every socket
is refused and the one HTTPS response comes from a fake handler.

  python3 -I ops/local-prod/test/test_stub_session.py
"""

import importlib.util
import io
import os
import socket
import subprocess
import sys
import tempfile
import unittest
import urllib.request
import urllib.response
from email.message import Message
from pathlib import Path

LP_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(LP_DIR))
import stub_session  # noqa: E402

spec = importlib.util.spec_from_file_location("acceptance", LP_DIR / "test" / "acceptance.py")
acceptance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acceptance)


def refuse_network(*_args, **_kwargs):
    raise AssertionError("a test tried to open a real connection")


socket.create_connection = refuse_network
socket.socket.connect = refuse_network

LOCAL_STUB = "DEPLOYMENT_ENV='local'\nLOCAL_CLERK_MODE='stub'\n"


def make_home(root, common_env=LOCAL_STUB):
    home = Path(root) / "home"
    (home / "env").mkdir(parents=True)
    (home / "certs").mkdir()
    (home / "clerk-mode").write_text("stub\n")
    if common_env is not None:
        (home / "env" / "common.env").write_text(common_env)
    # A real certificate, so the TLS context loads; no connection ever uses it.
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(home / "certs" / "key.pem"),
                    "-out", str(home / "certs" / "ca-bundle.pem"), "-subj", "/CN=test", "-days", "1"], capture_output=True, check=True)
    return home


class RedirectingHttps(urllib.request.BaseHandler):
    """Answers the first HTTPS request with a redirect to a non-mirror host."""

    handler_order = 100

    def __init__(self):
        self.seen = []

    def https_open(self, request):
        self.seen.append(request.full_url)
        headers = Message()
        headers["Location"] = "https://evil.example/steal"
        response = urllib.response.addinfourl(io.BytesIO(b""), headers, request.full_url, 302)
        response.msg = "Found"
        return response


class StaleSettingsTest(unittest.TestCase):
    """A home whose generated settings are missing or say anything but local
    and stub mints nothing and sends nothing, through every acceptance path."""

    CASES = {
        "missing common.env": None,
        "DEPLOYMENT_ENV=production": "DEPLOYMENT_ENV='production'\nLOCAL_CLERK_MODE='stub'\n",
        "DEPLOYMENT_ENV=staging": "DEPLOYMENT_ENV='staging'\nLOCAL_CLERK_MODE='stub'\n",
        "real Clerk mode": "DEPLOYMENT_ENV='local'\n",
    }

    def test_every_acceptance_path_refuses(self):
        for label, common in self.CASES.items():
            with self.subTest(label), tempfile.TemporaryDirectory() as root:
                phase = acceptance.Phase(make_home(root, common), Path(root) / "out")
                with self.assertRaises(stub_session.Refused):
                    phase.api("qa-admin", acceptance.STAFF, "GET", f"{acceptance.API}/admin/companies")
                with self.assertRaises(stub_session.Refused):
                    phase.download("qa-admin", "/admin/reports/payroll_register_pdf?pay_period_id=1", 1, Path(root) / "out" / "x.pdf")
                with self.assertRaises(stub_session.Refused):
                    phase.kiosk("GET", "/status", device_token="device")
                with self.assertRaises(stub_session.Refused):
                    stub_session.token(str(phase.state), "qa-admin", acceptance.STAFF)
                with self.assertRaises(stub_session.Refused):
                    stub_session.keys(str(phase.state))
                self.assertFalse((phase.state / "clerk-stub").exists(), "no key was created")


class RedirectTest(unittest.TestCase):
    def test_a_redirect_to_a_non_mirror_host_comes_back_unfollowed(self):
        with tempfile.TemporaryDirectory() as root:
            home = make_home(root)
            fake = RedirectingHttps()
            status, _ = stub_session.call(str(home), "stub-bearer", "GET", "https://api.cornerstone.localhost:8443/api/v1/up",
                                          origin=acceptance.STAFF, handlers=(fake,))
            self.assertEqual(status, 302)
            self.assertEqual(fake.seen, ["https://api.cornerstone.localhost:8443/api/v1/up"])

    def test_a_first_hop_off_the_mirror_is_refused_before_any_request(self):
        with tempfile.TemporaryDirectory() as root:
            home = make_home(root)
            fake = RedirectingHttps()
            for url in ("http://api.cornerstone.localhost:8443/up", "https://evil.example/up", "https://cornerstone.localhost.evil.test/up",
                        "https://user:pw@api.cornerstone.localhost:8443/up",
                        "https://@api.cornerstone.localhost:8443/up", "https://:@api.cornerstone.localhost:8443/up"):
                with self.subTest(url), self.assertRaises(stub_session.Refused):
                    stub_session.call(str(home), "stub-bearer", "GET", url, handlers=(fake,))
            self.assertEqual(fake.seen, [])


if __name__ == "__main__":
    unittest.main()

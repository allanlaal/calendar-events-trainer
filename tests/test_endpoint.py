import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
os.environ["TRAIN_SECRET"] = "test-secret"
os.environ["TRAIN_API_TOKEN"] = "test-token"
os.environ["TRAIN_DB"] = os.path.join(tempfile.mkdtemp(), "labels.db")
import train_endpoint as ep  # noqa: E402


class EndpointTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), ep.Handler)
        cls.base = f"http://127.0.0.1:{cls.server.server_address[1]}"
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def get(self, url, token=None):
        req = urllib.request.Request(url)
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, resp.read().decode()
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode()

    def test_signed_link_records_label(self):
        url = ep.train_url(self.base, "ignore_organizer", "12345", "Kohvik Tops")
        status, body = self.get(url)
        self.assertEqual(status, 200)
        self.assertIn("Ignore organizer", body)

        status, body = self.get(self.base + "/labels", token="test-token")
        labels = json.loads(body)["labels"]
        self.assertEqual(len(labels), 1)
        self.assertEqual(labels[0]["action"], "ignore_organizer")
        self.assertEqual(labels[0]["organizer"], "Kohvik Tops")

        req = urllib.request.Request(
            self.base + "/labels/ack", method="POST",
            data=json.dumps({"upto": labels[0]["seq"]}).encode(),
            headers={"Authorization": "Bearer test-token",
                     "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            self.assertEqual(json.loads(resp.read())["deleted"], 1)
        _, body = self.get(self.base + "/labels", token="test-token")
        self.assertEqual(json.loads(body)["labels"], [])

    def test_forged_link_rejected(self):
        status, _ = self.get(self.base + "/train?action=interested&id=999&sig=deadbeef")
        self.assertEqual(status, 403)

    def test_labels_require_token(self):
        status, _ = self.get(self.base + "/labels")
        self.assertEqual(status, 401)


if __name__ == "__main__":
    unittest.main()

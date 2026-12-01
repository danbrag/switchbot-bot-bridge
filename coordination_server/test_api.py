import io
import json
import sqlite3
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

from coordination_server.api import IDLE_MS, LEASE_MS, create_app, token_for


class CoordinationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.now = 1_000_000
        self.key = bytes(range(32))
        self.bot = str(uuid4())
        self.db = Path(self.tmp.name) / "coordination.sqlite"
        self.app = create_app(self.db, self.key, lambda: self.now)

    def request(self, operation, request_id, *, bot=None, token=None, scheme="https", **fields):
        bot = bot or self.bot
        if request_id is not None:
            fields["request_id"] = request_id
        body = json.dumps(fields).encode()
        environ = {
            "PATH_INFO": f"/v1/bots/{bot}/{operation}",
            "REQUEST_METHOD": "POST",
            "wsgi.url_scheme": scheme,
            "CONTENT_TYPE": "application/json",
            "CONTENT_LENGTH": str(len(body)),
            "HTTP_AUTHORIZATION": "Bearer " + (token or token_for(self.key, bot)),
            "wsgi.input": io.BytesIO(body),
        }
        response = []
        data = b"".join(self.app(environ, lambda status, headers: response.append(status)))
        status = int(response[0].split()[0])
        return status, json.loads(data) if data else None

    def test_two_phones_share_the_threshold(self):
        first = str(uuid4())
        status, result = self.request("claim", first)
        self.assertEqual((status, result), (200, {"lease_ms": LEASE_MS, "recent_activity": False}))
        self.assertEqual(self.request("finish", first, possible_write=True)[0], 204)
        self.now += IDLE_MS
        second = str(uuid4())
        self.assertTrue(self.request("claim", second)[1]["recent_activity"])
        self.assertEqual(self.request("finish", second, possible_write=False)[0], 204)
        self.now += 1
        self.assertFalse(self.request("claim", str(uuid4()))[1]["recent_activity"])

    def test_competing_phones_have_one_winner(self):
        def claim(_):
            return self.request("claim", str(uuid4()))[0]

        with ThreadPoolExecutor(max_workers=8) as pool:
            status = list(pool.map(claim, range(8)))
        self.assertEqual(status.count(200), 1)
        self.assertEqual(status.count(409), 7)

    def test_abandoned_lease_counts_as_activity_and_late_finish_cannot_release_new_owner(self):
        first, second = str(uuid4()), str(uuid4())
        self.assertEqual(self.request("claim", first)[0], 200)
        self.now += LEASE_MS
        self.assertTrue(self.request("claim", second)[1]["recent_activity"])
        self.assertEqual(self.request("finish", first, possible_write=True)[0], 204)
        self.assertEqual(self.request("claim", str(uuid4()))[0], 409)
        self.assertEqual(self.request("finish", second, possible_write=False)[0], 204)

    def test_claim_and_finish_are_safe_to_repeat_without_extending_the_lease(self):
        first = str(uuid4())
        self.assertEqual(self.request("claim", first)[1]["lease_ms"], LEASE_MS)
        self.now += 2000
        self.assertEqual(self.request("claim", first)[1]["lease_ms"], LEASE_MS - 2000)
        self.assertEqual(self.request("finish", first, possible_write=True)[0], 204)
        self.now += 1000
        self.assertEqual(self.request("finish", first, possible_write=True)[0], 204)
        self.assertEqual(self.request("claim", first)[0], 409)
        self.now += IDLE_MS
        self.assertFalse(self.request("claim", str(uuid4()))[1]["recent_activity"])

    def test_data_survives_restarting_a_worker(self):
        first = str(uuid4())
        self.request("claim", first)
        self.request("finish", first, possible_write=True)
        self.app = create_app(self.db, self.key, lambda: self.now)
        self.assertTrue(self.request("claim", str(uuid4()))[1]["recent_activity"])

    def test_separate_records_and_nonmutating_credential_verification(self):
        first, second, other_bot = str(uuid4()), str(uuid4()), str(uuid4())
        self.assertEqual(self.request("verify", None)[0], 204)
        self.assertEqual(self.request("verify", None, token="wrong")[0], 401)
        self.assertEqual(self.request("claim", first)[0], 200)
        self.assertFalse(self.request("claim", second, bot=other_bot)[1]["recent_activity"])
        self.request("finish", first, possible_write=True)
        self.assertTrue(self.request("claim", str(uuid4()))[1]["recent_activity"])
        self.assertEqual(self.request("claim", str(uuid4()), bot=other_bot)[0], 409)

    def test_manual_state_shares_a_report_and_resets_idle(self):
        self.assertIsNone(self.request("status", None)[1]["manual_state"])
        report_id = str(uuid4())
        status, report = self.request("manual", report_id, direction="off")
        self.assertEqual(status, 200)
        self.assertEqual(report["manual_state"], {"id": report_id, "direction": "off", "recorded_ms": self.now})
        self.assertEqual(self.request("status", None)[1], report)
        self.assertEqual(self.request("manual", report_id, direction="off")[1], report)
        self.assertEqual(self.request("manual", report_id, direction="on")[0], 400)
        self.assertTrue(self.request("claim", str(uuid4()))[1]["recent_activity"])
        self.assertIsNone(self.request("status", None, bot=str(uuid4()))[1]["manual_state"])

    def test_manual_state_serializes_with_actuation_and_persists(self):
        lease, report_id = str(uuid4()), str(uuid4())
        self.assertEqual(self.request("claim", lease)[0], 200)
        self.assertEqual(self.request("manual", report_id, direction="on")[0], 409)
        self.assertEqual(self.request("finish", lease, possible_write=False)[0], 204)
        self.assertEqual(self.request("manual", report_id, direction="on")[0], 200)
        self.app = create_app(self.db, self.key, lambda: self.now)
        self.assertEqual(self.request("status", None)[1]["manual_state"]["id"], report_id)

    def test_existing_timing_database_upgrades_without_erasing_activity(self):
        legacy = Path(self.tmp.name) / "legacy.sqlite"
        db = sqlite3.connect(legacy)
        with db:
            db.execute("""
                CREATE TABLE bots (bot_id TEXT PRIMARY KEY, last_possible_ms INTEGER,
                    request_id TEXT, lease_until_ms INTEGER, finished_id TEXT)
            """)
            db.execute("INSERT INTO bots (bot_id, last_possible_ms) VALUES (?, ?)", (self.bot, self.now))
        db.close()
        self.app = create_app(legacy, self.key, lambda: self.now)
        self.assertIsNone(self.request("status", None)[1]["manual_state"])
        self.assertTrue(self.request("claim", str(uuid4()))[1]["recent_activity"])

    def test_access_and_payload_contract(self):
        self.assertEqual(self.request("claim", str(uuid4()), token="wrong")[0], 401)
        other_token = token_for(self.key, str(uuid4()))
        self.assertEqual(self.request("claim", str(uuid4()), token=other_token)[0], 401)
        self.assertEqual(self.request("claim", str(uuid4()), scheme="http")[0], 400)
        self.assertEqual(self.request("claim", "bad")[0], 400)
        self.assertEqual(self.request("finish", str(uuid4()), possible_write="true")[0], 400)
        self.assertEqual(self.request("on", str(uuid4()))[0], 404)


if __name__ == "__main__":
    unittest.main()

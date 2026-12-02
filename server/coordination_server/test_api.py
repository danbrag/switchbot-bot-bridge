import base64
import io
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from uuid import uuid4

from coordination_server.api import (IDLE_MS, LEASE_MS, LOGIN_FAILURES, LOGIN_WINDOW_MS, create_app, hash_password,
                                     setup_token_for, token_for)


def call(app, path, *, token="", scheme="https", body=b"{}"):
    environ = {
        "PATH_INFO": path,
        "REQUEST_METHOD": "POST",
        "wsgi.url_scheme": scheme,
        "CONTENT_TYPE": "application/json",
        "CONTENT_LENGTH": str(len(body)),
        "HTTP_AUTHORIZATION": "Bearer " + token,
        "wsgi.input": io.BytesIO(body),
    }
    response = []
    data = b"".join(app(environ, lambda status, headers: response.append(status)))
    return int(response[0].split()[0]), json.loads(data) if data else None


def decode_code(output, prefix):
    line = output.strip()
    assert line.startswith(prefix), line
    encoded = line[len(prefix):]
    return json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))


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
        self.assertEqual(self.request("status", None)[1]["manual_state"], report["manual_state"])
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

    def claim_and_finish(self, direction, **kwargs):
        request_id = str(uuid4())
        self.assertEqual(self.request("claim", request_id)[0], 200)
        return request_id, self.request("finish", request_id, possible_write=True, direction=direction, **kwargs)[0]

    def test_fresh_bot_status_contract(self):
        self.assertEqual(self.request("status", None)[1],
                         {"manual_state": None, "last_confirmed": None, "bridge_seen_ms": None})

    def test_finish_direction_is_stored_and_returned(self):
        request_id, status = self.claim_and_finish("off")
        self.assertEqual(status, 204)
        self.assertEqual(self.request("status", None)[1]["last_confirmed"],
                         {"direction": "off", "recorded_ms": self.now, "request_id": request_id})
        self.assertIsNone(self.request("status", None, bot=str(uuid4()))[1]["last_confirmed"])

    def test_finish_direction_validation(self):
        request_id = str(uuid4())
        self.request("claim", request_id)
        self.assertEqual(self.request("finish", request_id, possible_write=False, direction="on")[0], 400)
        self.assertEqual(self.request("finish", request_id, possible_write=True, direction="up")[0], 400)
        self.assertEqual(self.request("finish", request_id, possible_write=True, direction=None)[0], 400)
        self.assertEqual(self.request("finish", request_id, possible_write=True, direction="on", extra=1)[0], 400)
        self.assertIsNone(self.request("status", None)[1]["last_confirmed"])
        # The lease is still held, and a plain finish still works for old clients.
        self.assertEqual(self.request("finish", request_id, possible_write=True)[0], 204)
        self.assertIsNone(self.request("status", None)[1]["last_confirmed"])

    def test_repeated_finish_does_not_overwrite_a_newer_confirmation(self):
        first, _ = self.claim_and_finish("on")
        self.now += 1000
        second, _ = self.claim_and_finish("off")
        self.now += 1000
        self.assertEqual(self.request("finish", first, possible_write=True, direction="on")[0], 409)
        self.assertEqual(self.request("finish", second, possible_write=True, direction="on")[0], 204)
        self.assertEqual(self.request("status", None)[1]["last_confirmed"],
                         {"direction": "off", "recorded_ms": self.now - 1000, "request_id": second})

    def test_manual_report_keeps_last_confirmed(self):
        request_id, _ = self.claim_and_finish("on")
        self.now += 1000
        self.request("manual", str(uuid4()), direction="off")
        status = self.request("status", None)[1]
        self.assertEqual(status["last_confirmed"]["request_id"], request_id)
        self.assertEqual(status["manual_state"]["direction"], "off")

    def test_presence_sets_bridge_seen_and_requires_auth(self):
        self.assertEqual(self.request("presence", None, token="wrong")[0], 401)
        self.assertIsNone(self.request("status", None)[1]["bridge_seen_ms"])
        self.assertEqual(self.request("presence", None), (204, None))
        self.assertEqual(self.request("status", None)[1]["bridge_seen_ms"], self.now)
        self.now += 60_000
        self.assertEqual(self.request("presence", None)[0], 204)
        self.assertEqual(self.request("status", None)[1]["bridge_seen_ms"], self.now)
        self.assertIsNone(self.request("status", None, bot=str(uuid4()))[1]["bridge_seen_ms"])
        self.assertEqual(self.request("presence", None, extra=1)[0], 400)

    def test_database_from_0_4_0_upgrades_in_place(self):
        legacy = Path(self.tmp.name) / "v040.sqlite"
        report_id = str(uuid4())
        db = sqlite3.connect(legacy)
        with db:
            db.execute("""
                CREATE TABLE bots (bot_id TEXT PRIMARY KEY, last_possible_ms INTEGER,
                    request_id TEXT, lease_until_ms INTEGER, finished_id TEXT)
            """)
            db.execute("""
                CREATE TABLE login_attempts (id INTEGER PRIMARY KEY CHECK(id = 1), failures INTEGER NOT NULL,
                    window_start_ms INTEGER NOT NULL, locked_until_ms INTEGER)
            """)
            db.execute("""
                CREATE TABLE manual_states (bot_id TEXT PRIMARY KEY, report_id TEXT NOT NULL,
                    direction TEXT NOT NULL CHECK(direction IN ('on', 'off')), recorded_ms INTEGER NOT NULL)
            """)
            db.execute("INSERT INTO bots (bot_id, last_possible_ms) VALUES (?, ?)", (self.bot, self.now))
            db.execute("INSERT INTO manual_states VALUES (?, ?, 'on', ?)", (self.bot, report_id, self.now))
        db.close()
        self.app = create_app(legacy, self.key, lambda: self.now)
        self.assertEqual(self.request("status", None)[1], {
            "manual_state": {"id": report_id, "direction": "on", "recorded_ms": self.now},
            "last_confirmed": None, "bridge_seen_ms": None})
        self.assertTrue(self.request("claim", str(uuid4()))[1]["recent_activity"])

    def test_access_and_payload_contract(self):
        self.assertEqual(self.request("claim", str(uuid4()), token="wrong")[0], 401)
        other_token = token_for(self.key, str(uuid4()))
        self.assertEqual(self.request("claim", str(uuid4()), token=other_token)[0], 401)
        self.assertEqual(self.request("claim", str(uuid4()), scheme="http")[0], 400)
        self.assertEqual(self.request("claim", "bad")[0], 400)
        self.assertEqual(self.request("finish", str(uuid4()), possible_write="true")[0], 400)
        self.assertEqual(self.request("on", str(uuid4()))[0], 404)


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.key = bytes(range(32))
        self.enrollment_key = bytes(range(32, 64))
        self.db = Path(self.tmp.name) / "coordination.sqlite"
        self.app = create_app(self.db, self.key, enrollment_key=self.enrollment_key)
        self.setup_token = setup_token_for(self.enrollment_key)

    def test_create_returns_a_working_record_without_storing_it(self):
        self.assertEqual(call(self.app, "/v1/bots/setup-check", token=self.setup_token)[0], 204)
        status, created = call(self.app, "/v1/bots/create", token=self.setup_token)
        self.assertEqual(status, 201)
        self.assertEqual(set(created), {"id", "token"})
        self.assertEqual(created["token"], token_for(self.key, created["id"]))
        verify = call(self.app, f"/v1/bots/{created['id']}/verify", token=created["token"])
        self.assertEqual(verify[0], 204)
        other = call(self.app, "/v1/bots/create", token=self.setup_token)[1]
        self.assertNotEqual(other["id"], created["id"])
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM bots").fetchone()[0], 0)

    def test_setup_requires_the_enrollment_token_and_https(self):
        bot_token = token_for(self.key, str(uuid4()))
        for path in ("/v1/bots/create", "/v1/bots/setup-check"):
            self.assertEqual(call(self.app, path, token="wrong")[0], 401)
            self.assertEqual(call(self.app, path, token=bot_token)[0], 401)
            self.assertEqual(call(self.app, path, token=self.setup_token, scheme="http")[0], 400)
            self.assertEqual(call(self.app, path, token=self.setup_token, body=b'{"name":"x"}')[0], 400)
        # The setup token is not a Bot token.
        self.assertEqual(call(self.app, f"/v1/bots/{uuid4()}/verify", token=self.setup_token)[0], 401)

    def test_setup_is_disabled_without_an_enrollment_key(self):
        app = create_app(self.db, self.key)
        self.assertEqual(call(app, "/v1/bots/create", token=self.setup_token)[0], 404)
        self.assertEqual(call(app, "/v1/bots/setup-check", token=self.setup_token)[0], 404)

    def test_command_line_codes(self):
        root = Path(__file__).resolve().parent.parent
        env = dict(os.environ, BOT_COORDINATION_KEY=self.key.hex(), BOT_ENROLLMENT_KEY=self.enrollment_key.hex())

        def run(*args, environment=env):
            return subprocess.run([sys.executable, "-m", "coordination_server.api", *args], cwd=root,
                                  env=environment, capture_output=True, text=True)

        setup = run("setup-code", "--server", "https://timing.example.com")
        self.assertEqual(setup.returncode, 0, setup.stderr)
        self.assertEqual(decode_code(setup.stdout, "bot-controller-server-v1:"),
                         {"server": "https://timing.example.com", "token": self.setup_token})
        issued = decode_code(run("issue", "--server", "https://timing.example.com").stdout, "bot-controller-v1:")
        self.assertEqual(issued["token"], token_for(self.key, issued["id"]))
        self.assertNotEqual(run("setup-code").returncode, 0)
        self.assertNotEqual(run("setup-code", "--server", "http://timing.example.com").returncode, 0)
        without = dict(env)
        del without["BOT_ENROLLMENT_KEY"]
        disabled = run("setup-code", "--server", "https://timing.example.com", environment=without)
        self.assertNotEqual(disabled.returncode, 0)
        self.assertIn("BOT_ENROLLMENT_KEY", disabled.stderr)


class PasswordLoginTests(unittest.TestCase):
    password = "correct horse battery"

    @classmethod
    def setUpClass(cls):
        cls.password_hash = hash_password(cls.password)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.now = 1_000_000
        self.key = bytes(range(32))
        self.enrollment_key = bytes(range(32, 64))
        self.db = Path(self.tmp.name) / "coordination.sqlite"
        self.app = create_app(self.db, self.key, lambda: self.now, enrollment_key=self.enrollment_key,
                              password_hash=self.password_hash)

    def login(self, password, app=None, scheme="https"):
        return call(app or self.app, "/v1/bots/login", scheme=scheme, body=json.dumps({"password": password}).encode())

    def test_correct_password_returns_the_setup_token(self):
        status, body = self.login(self.password)
        self.assertEqual((status, body), (200, {"token": setup_token_for(self.enrollment_key)}))
        created = call(self.app, "/v1/bots/create", token=body["token"])
        self.assertEqual(created[0], 201)

    def test_wrong_passwords_lock_sign_in_for_everyone_then_recover(self):
        for _ in range(LOGIN_FAILURES - 1):
            self.assertEqual(self.login("wrong")[0], 401)
        self.assertEqual(self.login(self.password)[0], 200)  # A success clears the count.
        for _ in range(LOGIN_FAILURES):
            self.assertEqual(self.login("wrong")[0], 401)
        self.assertEqual(self.login(self.password)[0], 429)  # Locked even for the right password.
        self.app = create_app(self.db, self.key, lambda: self.now, enrollment_key=self.enrollment_key,
                              password_hash=self.password_hash)
        self.assertEqual(self.login(self.password)[0], 429)  # The lock survives a restart.
        self.now += LOGIN_WINDOW_MS
        self.assertEqual(self.login(self.password)[0], 200)

    def test_failures_outside_the_window_do_not_add_up(self):
        for _ in range(LOGIN_FAILURES - 1):
            self.assertEqual(self.login("wrong")[0], 401)
        self.now += LOGIN_WINDOW_MS
        for _ in range(LOGIN_FAILURES - 1):
            self.assertEqual(self.login("wrong")[0], 401)
        self.assertEqual(self.login(self.password)[0], 200)

    def test_login_contract(self):
        self.assertEqual(self.login(self.password, scheme="http")[0], 400)
        self.assertEqual(call(self.app, "/v1/bots/login", body=b'{"password":1}')[0], 400)
        self.assertEqual(call(self.app, "/v1/bots/login", body=b'{"password":"x","extra":1}')[0], 400)
        self.assertEqual(self.login("x" * 300)[0], 400)
        without_password = create_app(self.db, self.key, enrollment_key=self.enrollment_key)
        self.assertEqual(self.login(self.password, app=without_password)[0], 404)
        without_enrollment = create_app(self.db, self.key, password_hash=self.password_hash)
        self.assertEqual(self.login(self.password, app=without_enrollment)[0], 404)
        with self.assertRaises(ValueError):
            create_app(self.db, self.key, password_hash="plain-text-password")

    def test_hash_password_command(self):
        root = Path(__file__).resolve().parent.parent
        run = lambda text: subprocess.run([sys.executable, "-m", "coordination_server.api", "hash-password", "--stdin"],
                                          cwd=root, input=text, capture_output=True, text=True)
        result = run(self.password + "\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        name, value = result.stdout.strip().split("=", 1)
        self.assertEqual(name, "BOT_SERVER_PASSWORD_HASH")
        self.assertNotIn("$", value)
        app = create_app(self.db, self.key, enrollment_key=self.enrollment_key, password_hash=value)
        self.assertEqual(self.login(self.password, app=app)[0], 200)
        self.assertNotEqual(run("short\n").returncode, 0)

class WatchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.now = 1_000_000
        self.key = bytes(range(32))
        self.bot = str(uuid4())
        self.db = Path(self.tmp.name) / "coordination.sqlite"
        self.token = token_for(self.key, self.bot)
        self.app = self.make_app()

    def make_app(self, **options):
        options = {"watch_seconds": 0.4, "watch_interval": 0.02, **options}
        return create_app(self.db, self.key, lambda: self.now, **options)

    def watch(self, cursor, *, app=None, token=None, body=None):
        payload = json.dumps({"cursor": cursor} if body is None else body).encode()
        return call(app or self.app, f"/v1/bots/{self.bot}/watch", token=self.token if token is None else token,
                    body=payload)

    def manual(self, direction="on"):
        return call(self.app, f"/v1/bots/{self.bot}/manual", token=self.token,
                    body=json.dumps({"request_id": str(uuid4()), "direction": direction}).encode())

    def test_null_cursor_returns_immediately_with_a_cursor(self):
        started = time.monotonic()
        status, reply = self.watch(None)
        self.assertEqual(status, 200)
        self.assertLess(time.monotonic() - started, 0.3)
        self.assertRegex(reply["cursor"], r"^[0-9a-f]{64}$")
        self.assertIsNone(reply["manual_state"])
        self.assertIsNone(reply["last_confirmed"])
        self.assertIn("bridge_seen_ms", reply)

    def test_unchanged_cursor_waits_for_the_deadline(self):
        cursor = self.watch(None)[1]["cursor"]
        started = time.monotonic()
        status, reply = self.watch(cursor)
        self.assertEqual(status, 200)
        self.assertGreaterEqual(time.monotonic() - started, 0.35)
        self.assertEqual(reply["cursor"], cursor)

    def test_presence_alone_does_not_wake_a_watch(self):
        cursor = self.watch(None)[1]["cursor"]
        call(self.app, f"/v1/bots/{self.bot}/presence", token=self.token)
        self.assertEqual(self.watch(cursor)[1]["cursor"], cursor)

    def test_a_change_from_another_thread_returns_early(self):
        app = self.make_app(watch_seconds=5)
        cursor = self.watch(None, app=app)[1]["cursor"]

        def change():
            time.sleep(0.15)
            return self.manual("off")

        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(change)
            started = time.monotonic()
            status, reply = self.watch(cursor, app=app)
            elapsed = time.monotonic() - started
            self.assertEqual(future.result()[0], 200)
        self.assertEqual(status, 200)
        self.assertLess(elapsed, 2)
        self.assertNotEqual(reply["cursor"], cursor)
        self.assertEqual(reply["manual_state"]["direction"], "off")

    def test_confirmation_changes_the_cursor(self):
        cursor = self.watch(None)[1]["cursor"]
        request_id = str(uuid4())
        self.assertEqual(call(self.app, f"/v1/bots/{self.bot}/claim", token=self.token,
                              body=json.dumps({"request_id": request_id}).encode())[0], 200)
        call(self.app, f"/v1/bots/{self.bot}/finish", token=self.token,
             body=json.dumps({"request_id": request_id, "possible_write": True, "direction": "on"}).encode())
        reply = self.watch(cursor)[1]
        self.assertNotEqual(reply["cursor"], cursor)
        self.assertEqual(reply["last_confirmed"]["direction"], "on")

    def test_invalid_bodies_are_rejected(self):
        for body in ({}, {"cursor": 5}, {"cursor": "abc"}, {"cursor": "A" * 64}, {"cursor": None, "x": 1}):
            self.assertEqual(self.watch(None, body=body)[0], 400, body)

    def test_bad_token_is_rejected_before_waiting(self):
        started = time.monotonic()
        self.assertEqual(self.watch(None, token="wrong")[0], 401)
        self.assertEqual(self.watch("0" * 64, token="wrong")[0], 401)
        self.assertLess(time.monotonic() - started, 0.3)

    def test_capacity_is_bounded_and_released(self):
        self.assertEqual(self.watch(None, app=self.make_app(watch_slots=0)), (503, {"error": "watch_capacity"}))
        app = self.make_app(watch_slots=1, watch_seconds=0.5)
        cursor = self.watch(None, app=app)[1]["cursor"]
        with ThreadPoolExecutor(max_workers=1) as pool:
            held = pool.submit(self.watch, cursor, app=app)
            time.sleep(0.15)
            self.assertEqual(self.watch(cursor, app=app)[0], 503)
            self.assertEqual(held.result()[0], 200)
        self.assertEqual(self.watch(None, app=app)[0], 200)

    def test_unknown_bot_behaves_like_status(self):
        status, reply = self.watch(None)
        self.assertEqual(status, 200)
        self.assertEqual({k: reply[k] for k in ("manual_state", "last_confirmed", "bridge_seen_ms")},
                         call(self.app, f"/v1/bots/{self.bot}/status", token=self.token)[1])


if __name__ == "__main__":
    unittest.main()

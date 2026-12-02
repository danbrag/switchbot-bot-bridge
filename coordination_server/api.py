"""Shared Bot timing and command reservations. The service never controls a Bot."""

import argparse
import base64
import getpass
import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import sys
import time
import threading
from contextlib import closing
from http import HTTPStatus
from urllib.parse import urlsplit
from uuid import UUID, uuid4


LEASE_MS = 90_000
IDLE_MS = 45_000
ROUTE = re.compile(r"/v1/bots/([0-9a-f-]{36})/(claim|finish|verify|manual|status|presence|watch)")
WATCH_SECONDS = 20
WATCH_INTERVAL = 0.25
# With 16 gthread workers per process, leave at least 8 free for commands/health.
WATCH_SLOTS = 8
SETUP_ROUTE = re.compile(r"/v1/bots/(create|setup-check)")
LOGIN_ROUTE = "/v1/bots/login"
LOGIN_FAILURES = 5
LOGIN_WINDOW_MS = 15 * 60_000
SCRYPT = {"n": 2 ** 15, "r": 8, "p": 1}
MAX_BODY = 1024


class APIError(Exception):
    def __init__(self, status, code):
        self.status = status
        self.code = code
        super().__init__(code)


def canonical_id(value):
    if not isinstance(value, str):
        raise ValueError("Expected a UUID")
    canonical = str(UUID(value))
    if value != canonical:
        raise ValueError("Expected a canonical lowercase UUID")
    return canonical


def token_for(key, bot_id):
    return hmac.new(key, ("bot-coordination-v1:" + bot_id).encode(), hashlib.sha256).hexdigest()


def setup_token_for(enrollment_key):
    return hmac.new(enrollment_key, b"bot-setup-v1", hashlib.sha256).hexdigest()


def hash_password(password, salt=None):
    """Returns a scrypt hash that needs no quoting in a Compose .env file (no $ characters)."""
    salt = salt or secrets.token_bytes(16)
    digest = hashlib.scrypt(password.encode(), salt=salt, **SCRYPT, maxmem=64 * 1024 * 1024, dklen=32)
    return f"scrypt:{SCRYPT['n']}:{SCRYPT['r']}:{SCRYPT['p']}:{salt.hex()}:{digest.hex()}"


def check_password(password, stored):
    try:
        scheme, n, r, p, salt, expected = stored.split(":")
        if scheme != "scrypt":
            return False
        digest = hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt), n=int(n), r=int(r), p=int(p),
                                maxmem=64 * 1024 * 1024, dklen=32)
    except (ValueError, TypeError):
        return False
    return hmac.compare_digest(digest.hex(), expected)


def valid_password_hash(stored):
    parts = stored.split(":")
    if len(parts) != 6 or parts[0] != "scrypt" or not all(part.isdigit() for part in parts[1:4]):
        return False
    try:
        return len(bytes.fromhex(parts[4])) >= 16 and len(bytes.fromhex(parts[5])) == 32
    except ValueError:
        return False


def encode_code(prefix, payload):
    data = json.dumps(payload, separators=(",", ":")).encode()
    return prefix + base64.urlsafe_b64encode(data).decode().rstrip("=")


class Reservations:
    def __init__(self, db_path, clock_ms=None):
        self.db_path = db_path
        self.clock_ms = clock_ms or (lambda: time.time_ns() // 1_000_000)
        with closing(self.connect()) as db, db:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("BEGIN IMMEDIATE")
            db.execute("""
                CREATE TABLE IF NOT EXISTS bots (
                    bot_id TEXT PRIMARY KEY,
                    last_possible_ms INTEGER,
                    request_id TEXT,
                    lease_until_ms INTEGER,
                    finished_id TEXT
                )
            """)
            db.execute("""
                CREATE TABLE IF NOT EXISTS login_attempts (
                    id INTEGER PRIMARY KEY CHECK(id = 1),
                    failures INTEGER NOT NULL,
                    window_start_ms INTEGER NOT NULL,
                    locked_until_ms INTEGER
                )
            """)
            db.execute("""
                CREATE TABLE IF NOT EXISTS manual_states (
                    bot_id TEXT PRIMARY KEY,
                    report_id TEXT NOT NULL,
                    direction TEXT NOT NULL CHECK(direction IN ('on', 'off')),
                    recorded_ms INTEGER NOT NULL
                )
            """)
            db.execute("""
                CREATE TABLE IF NOT EXISTS confirmations (
                    bot_id TEXT PRIMARY KEY,
                    direction TEXT NOT NULL CHECK(direction IN ('on', 'off')),
                    recorded_ms INTEGER NOT NULL,
                    request_id TEXT NOT NULL
                )
            """)
            db.execute("""
                CREATE TABLE IF NOT EXISTS presence (
                    bot_id TEXT PRIMARY KEY,
                    seen_ms INTEGER NOT NULL
                )
            """)

    def connect(self):
        connection = sqlite3.connect(self.db_path, timeout=2)
        connection.row_factory = sqlite3.Row
        return connection

    def claim(self, bot_id, request_id):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock_ms()
            db.execute("INSERT OR IGNORE INTO bots (bot_id) VALUES (?)", (bot_id,))
            row = db.execute("SELECT * FROM bots WHERE bot_id = ?", (bot_id,)).fetchone()
            last = row["last_possible_ms"]
            expires = row["lease_until_ms"]
            if row["request_id"] is not None and expires > now:
                if row["request_id"] != request_id:
                    raise APIError(HTTPStatus.CONFLICT, "busy")
            else:
                if request_id in (row["request_id"], row["finished_id"]):
                    raise APIError(HTTPStatus.CONFLICT, "stale")
                if expires is not None:
                    # An abandoned reservation may have reached the phone's write.
                    last = max(last or 0, expires)
                expires = now + LEASE_MS
                db.execute("""
                    UPDATE bots SET last_possible_ms = ?, request_id = ?, lease_until_ms = ?,
                        finished_id = COALESCE(request_id, finished_id)
                    WHERE bot_id = ?
                """, (last, request_id, expires, bot_id))
            return {
                "lease_ms": expires - now,
                "recent_activity": last is not None and now - last <= IDLE_MS,
            }

    def finish(self, bot_id, request_id, possible_write, direction=None):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock_ms()
            row = db.execute("SELECT * FROM bots WHERE bot_id = ?", (bot_id,)).fetchone()
            if row is None:
                raise APIError(HTTPStatus.CONFLICT, "stale")
            if row["finished_id"] == request_id:
                return
            if row["request_id"] != request_id or row["lease_until_ms"] <= now:
                raise APIError(HTTPStatus.CONFLICT, "stale")
            last = max(row["last_possible_ms"] or 0, now) if possible_write else row["last_possible_ms"]
            db.execute("""
                UPDATE bots SET last_possible_ms = ?, request_id = NULL, lease_until_ms = NULL, finished_id = ?
                WHERE bot_id = ?
            """, (last, request_id, bot_id))
            if direction is not None:
                db.execute("""
                    INSERT INTO confirmations (bot_id, direction, recorded_ms, request_id) VALUES (?, ?, ?, ?)
                    ON CONFLICT(bot_id) DO UPDATE SET direction = excluded.direction,
                        recorded_ms = excluded.recorded_ms, request_id = excluded.request_id
                """, (bot_id, direction, now, request_id))

    def record_presence(self, bot_id):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("""
                INSERT INTO presence (bot_id, seen_ms) VALUES (?, ?)
                ON CONFLICT(bot_id) DO UPDATE SET seen_ms = excluded.seen_ms
            """, (bot_id, self.clock_ms()))

    def login(self, check):
        """Runs one password check under a server-wide limit on failed attempts."""
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock_ms()
            row = db.execute("SELECT * FROM login_attempts WHERE id = 1").fetchone()
            failures, window_start = (0, now) if row is None else (row["failures"], row["window_start_ms"])
            if row is not None and row["locked_until_ms"] is not None and row["locked_until_ms"] > now:
                raise APIError(HTTPStatus.TOO_MANY_REQUESTS, "locked")
            if now - window_start >= LOGIN_WINDOW_MS:
                failures, window_start = 0, now
            if check():
                db.execute("DELETE FROM login_attempts")
                return True
            failures += 1
            locked = now + LOGIN_WINDOW_MS if failures >= LOGIN_FAILURES else None
            db.execute("""
                INSERT INTO login_attempts (id, failures, window_start_ms, locked_until_ms) VALUES (1, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET failures = excluded.failures,
                    window_start_ms = excluded.window_start_ms, locked_until_ms = excluded.locked_until_ms
            """, (0 if locked else failures, now if locked else window_start, locked))
            return False

    @staticmethod
    def manual_value(db, bot_id):
        row = db.execute("""
            SELECT report_id AS id, direction, recorded_ms FROM manual_states WHERE bot_id = ?
        """, (bot_id,)).fetchone()
        return dict(row) if row is not None else None

    def manual_status(self, bot_id):
        with closing(self.connect()) as db:
            confirmed = db.execute("""
                SELECT direction, recorded_ms, request_id FROM confirmations WHERE bot_id = ?
            """, (bot_id,)).fetchone()
            seen = db.execute("SELECT seen_ms FROM presence WHERE bot_id = ?", (bot_id,)).fetchone()
            return {
                "manual_state": self.manual_value(db, bot_id),
                "last_confirmed": dict(confirmed) if confirmed is not None else None,
                "bridge_seen_ms": seen["seen_ms"] if seen is not None else None,
            }

    def record_manual(self, bot_id, report_id, direction):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = self.clock_ms()
            previous = self.manual_value(db, bot_id)
            if previous is not None and previous["id"] == report_id:
                if direction != previous["direction"]:
                    raise ValueError("Request ID reused for a different report")
                return {"manual_state": previous}
            db.execute("INSERT OR IGNORE INTO bots (bot_id) VALUES (?)", (bot_id,))
            row = db.execute("SELECT * FROM bots WHERE bot_id = ?", (bot_id,)).fetchone()
            if row["lease_until_ms"] is not None and row["lease_until_ms"] > now:
                raise APIError(HTTPStatus.CONFLICT, "busy")
            recorded = max(now, previous["recorded_ms"] + 1) if previous is not None else now
            last_activity = max(row["last_possible_ms"] or 0, recorded)
            db.execute("""
                UPDATE bots SET last_possible_ms = ?, finished_id = COALESCE(request_id, finished_id),
                    request_id = NULL, lease_until_ms = NULL WHERE bot_id = ?
            """, (last_activity, bot_id))
            db.execute("""
                INSERT INTO manual_states (bot_id, report_id, direction, recorded_ms) VALUES (?, ?, ?, ?)
                ON CONFLICT(bot_id) DO UPDATE SET report_id = excluded.report_id,
                    direction = excluded.direction, recorded_ms = excluded.recorded_ms
            """, (bot_id, report_id, direction, recorded))
            return {"manual_state": self.manual_value(db, bot_id)}


def read_body(environ):
    size = int(environ.get("CONTENT_LENGTH") or 0)
    if not 0 < size <= MAX_BODY:
        raise ValueError("Invalid body size")
    if environ.get("CONTENT_TYPE", "").split(";", 1)[0] != "application/json":
        raise ValueError("Expected JSON")
    value = json.loads(environ["wsgi.input"].read(size))
    if not isinstance(value, dict):
        raise ValueError("Expected an object")
    return value


def respond(start_response, status, body=None):
    headers = [("Cache-Control", "no-store")]
    payload = None if body is None else json.dumps(body, separators=(",", ":")).encode()
    if payload is not None:
        headers.extend([("Content-Type", "application/json"), ("Content-Length", str(len(payload)))])
    start_response(f"{status.value} {status.phrase}", headers)
    return [] if payload is None else [payload]


def create_app(db_path, key, clock_ms=None, enrollment_key=None, password_hash=None,
               watch_seconds=WATCH_SECONDS, watch_interval=WATCH_INTERVAL, watch_slots=WATCH_SLOTS):
    if len(key) != 32:
        raise ValueError("The server key must contain 32 random bytes")
    if enrollment_key is not None and len(enrollment_key) != 32:
        raise ValueError("The enrollment key must contain 32 random bytes")
    if password_hash is not None and not valid_password_hash(password_hash):
        raise ValueError("The server password hash must come from the hash-password command")
    reservations = Reservations(db_path, clock_ms)
    watchers = threading.BoundedSemaphore(watch_slots)

    def watch(bot_id, cursor, start_response):
        # No SQLite transaction or process-local notification is held while waiting.
        # Checking the DB also observes writes from other Gunicorn workers.
        if not watchers.acquire(blocking=False):
            raise APIError(HTTPStatus.SERVICE_UNAVAILABLE, "watch_capacity")
        try:
            deadline = time.monotonic() + watch_seconds
            while True:
                status = reservations.manual_status(bot_id)
                state = {k: status[k] for k in ("manual_state", "last_confirmed")}
                current = hashlib.sha256(json.dumps(state, sort_keys=True).encode()).hexdigest()
                if cursor != current or time.monotonic() >= deadline:
                    return respond(start_response, HTTPStatus.OK, dict(status, cursor=current))
                time.sleep(min(watch_interval, max(0, deadline - time.monotonic())))
        finally:
            watchers.release()

    def login(environ, start_response):
        # Password sign-in hands out the same setup token as a setup code, so it needs both settings.
        if enrollment_key is None or password_hash is None:
            raise APIError(HTTPStatus.NOT_FOUND, "not_found")
        body = read_body(environ)
        if set(body) != {"password"} or not isinstance(body["password"], str) or len(body["password"]) > 256:
            raise ValueError("Expected a password")
        if not reservations.login(lambda: check_password(body["password"], password_hash)):
            raise APIError(HTTPStatus.UNAUTHORIZED, "unauthorized")
        return respond(start_response, HTTPStatus.OK, {"token": setup_token_for(enrollment_key)})

    def setup(environ, start_response, operation):
        # Without an enrollment key, records can only be created from the server's command line.
        if enrollment_key is None:
            raise APIError(HTTPStatus.NOT_FOUND, "not_found")
        supplied = environ.get("HTTP_AUTHORIZATION", "").encode("utf-8")
        expected = ("Bearer " + setup_token_for(enrollment_key)).encode()
        if not hmac.compare_digest(supplied, expected):
            raise APIError(HTTPStatus.UNAUTHORIZED, "unauthorized")
        if read_body(environ):
            raise ValueError("Unexpected field")
        if operation == "setup-check":
            return respond(start_response, HTTPStatus.NO_CONTENT)
        # Tokens are derived from the server key, so a new record needs no storage until it's used.
        bot_id = str(uuid4())
        return respond(start_response, HTTPStatus.CREATED, {"id": bot_id, "token": token_for(key, bot_id)})

    def application(environ, start_response):
        try:
            if environ["PATH_INFO"] == "/healthz" and environ["REQUEST_METHOD"] == "GET":
                return respond(start_response, HTTPStatus.OK, {"status": "ok"})
            match = ROUTE.fullmatch(environ["PATH_INFO"])
            setup_match = SETUP_ROUTE.fullmatch(environ["PATH_INFO"])
            is_login = environ["PATH_INFO"] == LOGIN_ROUTE
            if (match is None and setup_match is None and not is_login) or environ["REQUEST_METHOD"] != "POST":
                raise APIError(HTTPStatus.NOT_FOUND, "not_found")
            if environ.get("wsgi.url_scheme") != "https":
                raise APIError(HTTPStatus.BAD_REQUEST, "https_required")
            if is_login:
                return login(environ, start_response)
            if setup_match is not None:
                return setup(environ, start_response, setup_match.group(1))
            bot_id, operation = match.groups()
            canonical_id(bot_id)
            authorization = environ.get("HTTP_AUTHORIZATION", "")
            supplied = authorization.encode("utf-8")
            expected = ("Bearer " + token_for(key, bot_id)).encode()
            if not hmac.compare_digest(supplied, expected):
                raise APIError(HTTPStatus.UNAUTHORIZED, "unauthorized")

            body = read_body(environ)
            if operation == "watch":
                if set(body) != {"cursor"} or (body["cursor"] is not None and
                    (not isinstance(body["cursor"], str) or not re.fullmatch(r"[0-9a-f]{64}", body["cursor"]))):
                    raise ValueError("Expected a watch cursor or null")
                return watch(bot_id, body["cursor"], start_response)
            if operation in ("verify", "presence"):
                if body:
                    raise ValueError("Unexpected field")
                if operation == "presence":
                    reservations.record_presence(bot_id)
                return respond(start_response, HTTPStatus.NO_CONTENT)
            if operation == "status":
                if body:
                    raise ValueError("Unexpected field")
                return respond(start_response, HTTPStatus.OK, reservations.manual_status(bot_id))
            if operation == "manual":
                if set(body) != {"request_id", "direction"} or body["direction"] not in ("on", "off"):
                    raise ValueError("Expected ON or OFF")
                report_id = canonical_id(body["request_id"])
                return respond(start_response, HTTPStatus.OK,
                               reservations.record_manual(bot_id, report_id, body["direction"]))
            request_id = canonical_id(body.get("request_id"))
            if operation == "claim":
                if set(body) != {"request_id"}:
                    raise ValueError("Unexpected field")
                return respond(start_response, HTTPStatus.OK, reservations.claim(bot_id, request_id))

            if not {"request_id", "possible_write"} <= set(body) <= {"request_id", "possible_write", "direction"} \
                    or type(body["possible_write"]) is not bool:
                raise ValueError("Expected a Boolean possible_write")
            direction = body.get("direction")
            if "direction" in body and (not body["possible_write"] or direction not in ("on", "off")):
                raise ValueError("Expected ON or OFF with a possible write")
            reservations.finish(bot_id, request_id, body["possible_write"], direction)
            return respond(start_response, HTTPStatus.NO_CONTENT)
        except ValueError:
            return respond(start_response, HTTPStatus.BAD_REQUEST, {"error": "invalid_request"})
        except APIError as error:
            return respond(start_response, error.status, {"error": error.code})
        except sqlite3.Error:
            return respond(start_response, HTTPStatus.SERVICE_UNAVAILABLE, {"error": "store_unavailable"})

    return application


def hex_key(name, required):
    value = os.environ.get(name, "")
    if not value and not required:
        return None
    try:
        key = bytes.fromhex(value)
    except ValueError:
        key = b""
    if len(key) != 32:
        raise SystemExit(f"Set {name} to a secret, random 32-byte value encoded as hex.")
    return key


def key_from_environment():
    return hex_key("BOT_COORDINATION_KEY", required=True)


def enrollment_key_from_environment():
    return hex_key("BOT_ENROLLMENT_KEY", required=False)


def password_hash_from_environment():
    value = os.environ.get("BOT_SERVER_PASSWORD_HASH", "").strip()
    if not value:
        return None
    if not valid_password_hash(value):
        raise SystemExit("BOT_SERVER_PASSWORD_HASH must be the full line printed by the hash-password command.")
    return value


def from_environment():
    return create_app(os.environ["BOT_COORDINATION_DB"], key_from_environment(),
                      enrollment_key=enrollment_key_from_environment(),
                      password_hash=password_hash_from_environment())


def read_new_password(from_stdin):
    if from_stdin:
        password = sys.stdin.readline().rstrip("\n")
    else:
        password = getpass.getpass("Server password: ")
        if getpass.getpass("Repeat password: ") != password:
            raise SystemExit("The passwords didn't match.")
    if len(password) < 12:
        raise SystemExit("Use a password of at least 12 characters.")
    if len(password) > 256:
        raise SystemExit("Use a password of at most 256 characters.")
    return password


def main():
    parser = argparse.ArgumentParser(description="Issue shared Bot credentials.")
    parser.add_argument("command", choices=["issue", "setup-code", "hash-password"],
                        help="issue: a code for one new shared Bot. setup-code: a code that lets an iPhone "
                             "create shared Bot records itself (requires BOT_ENROLLMENT_KEY). hash-password: "
                             "the BOT_SERVER_PASSWORD_HASH line for signing in from the app.")
    parser.add_argument("--server", help="HTTPS server address to include in the code")
    parser.add_argument("--stdin", action="store_true", help="hash-password: read the password from standard input")
    args = parser.parse_args()
    if args.command == "hash-password":
        print("BOT_SERVER_PASSWORD_HASH=" + hash_password(read_new_password(args.stdin)))
        return
    if args.command == "setup-code" and not args.server:
        parser.error("setup-code requires --server")
    if args.server:
        address = urlsplit(args.server)
        if address.scheme != "https" or not address.hostname or address.username is not None \
                or address.query or address.fragment:
            parser.error("--server must be an HTTPS address without credentials, a query, or a fragment")
    if args.command == "setup-code":
        enrollment_key = enrollment_key_from_environment()
        if enrollment_key is None:
            raise SystemExit("Set BOT_ENROLLMENT_KEY to enable in-app Bot creation, then restart the service.")
        print(encode_code("bot-controller-server-v1:",
                          {"server": args.server, "token": setup_token_for(enrollment_key)}))
        return
    key = key_from_environment()
    bot_id = str(uuid4())
    token = token_for(key, bot_id)
    if args.server:
        print(encode_code("bot-controller-v1:", {"server": args.server, "id": bot_id, "token": token}))
    else:
        print("Shared Bot ID:", bot_id)
        print("Access token:", token)


if __name__ == "__main__":
    main()

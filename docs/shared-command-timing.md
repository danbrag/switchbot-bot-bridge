# Shared command timing

Use this option when multiple iPhones control the same physical SwitchBot. Each phone still connects directly by Bluetooth. The optional server coordinates one request at a time per Bot and shares the activity needed for the 45-second wake decision. History, acknowledgments, Bot names, room names, and Bluetooth identifiers stay on each phone.

## Enroll each physical Bot

1. Issue a **different shared Bot ID and token for each physical Bot** using the server command below. Keep a private mapping of the IDs to physical devices. Duplicate names are fine.
2. On the first iPhone, open the intended Bot’s **History & details → Shared command timing**. Enter the HTTPS server address, the Bot’s shared ID, and its access token. **Save** checks the credential and links it to that saved Bot.
3. On the second iPhone, discover and save the same physical Bot over Bluetooth. If several identical Bots are nearby, bring the phone next to the intended one and identify it before linking. Open its **Shared command timing** and enter the exact same address, ID, and token. Each phone keeps the Bluetooth identifier it discovered locally.
4. Repeat for another Bot with that Bot’s distinct credentials. The app rejects linking one shared record to two saved Bots on the same iPhone. Enable the wake preference on each phone that needs it, with the tap and delay verified on the attached thermostat.

App Intents use the saved Bot’s enrollment automatically. The **Get Last Command** action continues to return the iPhone’s local acknowledgment history. A manual touch, a Bot schedule, or a write from the official SwitchBot app is outside the shared timer.

## Run on a VPS

The service uses Python’s standard library and a single SQLite database. Use a production WSGI server such as Gunicorn behind the VPS’s HTTPS reverse proxy. Keep the WSGI listener on loopback. The example paths below are for a dedicated non-root service account. [Gunicorn deployment](https://gunicorn.org/deploy/) · [SQLite transactions](https://www.sqlite.org/lang_transaction.html)

Place the `coordination_server` directory under `/opt/bot-controller` so the entry point is `/opt/bot-controller/coordination_server/api.py`. Have the service account own a private data directory such as `/var/lib/bot-controller-timing`.

Create a virtual environment for the WSGI runner, then install Gunicorn into that environment.

```sh
python3 -m venv /opt/bot-controller/.venv
/opt/bot-controller/.venv/bin/python -m pip install gunicorn
```

Generate a random 32-byte server key. Store it in the service’s protected environment or secret store. Keep the value out of Git and command arguments.

```sh
openssl rand -hex 32
```

Set these environment variables for Gunicorn and use the same key when issuing credentials.

| Variable | Example |
|---|---|
| `BOT_COORDINATION_KEY` | The generated hex value |
| `BOT_COORDINATION_DB` | `/var/lib/bot-controller-timing/timing.sqlite3` |

From `/opt/bot-controller`, start the service with two workers sharing the same SQLite file.

```sh
/opt/bot-controller/.venv/bin/gunicorn --bind 127.0.0.1:8789 --workers 2 \
  --forwarded-allow-ips=127.0.0.1 'coordination_server.api:from_environment()'
```

Use the same command as the service’s `ExecStart` to keep it running across reboots. Set a protected `EnvironmentFile` or equivalent secret injection, `WorkingDirectory=/opt/bot-controller`, and the dedicated service user. Keep the database and key on the host. Restarting the process preserves the timing records.

In the HTTPS virtual host for the coordination service, proxy the API to the loopback listener. Replace the forwarded HTTPS headers at the proxy boundary.

```nginx
location /v1/bots/ {
    client_max_body_size 1k;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-SSL "";
    proxy_set_header X-Forwarded-Protocol "";
    proxy_set_header SCRIPT_NAME "";
    proxy_set_header PATH_INFO "";
    proxy_pass http://127.0.0.1:8789;
}
```

From `/opt/bot-controller`, run the credential issuer once for each physical Bot with `BOT_COORDINATION_KEY` set. It prints that Bot’s ID and scoped token. Store those in a password manager and enter them on the participating iPhones.

```sh
/opt/bot-controller/.venv/bin/python -m coordination_server.api issue
```

Keep the server key stable when restarting or replacing processes. A key rotation invalidates issued tokens and requires re-enrollment.

## Behavior and failure handling

- The server validates a Bot-scoped bearer token on every request. The client validates HTTPS, rejects redirects, and stores the token in the phone’s Keychain. An enrollment check has no actuation side effect.
- SQLite grants one 90-second reservation per shared Bot. Each iPhone checks the reservation immediately before writing to Bluetooth. Two phones cannot acquire live reservations for the same Bot at the same time. Separate Bot IDs are independent.
- An acknowledged wake tap and the requested action are still separate local attempts. Following a possible write, the server timestamps the completion report. This is conservative because Bluetooth acknowledgment and the network round trip can follow the actual write. It is an activity estimate.
- If the server cannot grant a reservation, the app records **Not sent** for shared actuation. Bluetooth info refresh stays local. A lost completion response can leave the reservation in place until expiry. An abandoned reservation counts as possible activity at expiry. The app preserves any local Bot acknowledgment and surfaces the releases it could not confirm.
- A phone with shared timing turned off uses its local history. Every phone expected to participate must join the same record. A fresh enrollment does not upload old local history.

## Verify

Run the service’s contract and SQLite concurrency tests from the app repo.

```sh
python3 -m unittest discover -s coordination_server -v
```

Local verification covered seven service tests and a loopback HTTPS smoke test with two synthetic clients. The remote VPS and two-iPhone physical setup remain to be verified.

Once the service is reachable through HTTPS, pair two iPhones with one safe Bot and use the same enrollment. Run one command on the first phone, then run one within 45 seconds on the second. The second phone should skip the wake tap even with an empty local history. Trigger simultaneous requests and verify one write sequence and a **Not sent** result on the other phone. Add a second physical Bot with a different ID and confirm its timing is independent. Then test a failed server connection and verify neither phone actuates the shared Bot while unable to claim it. Use the [physical-device checklist](physical-device-checklist.md) for the Bluetooth and Shortcut lifecycle cases.

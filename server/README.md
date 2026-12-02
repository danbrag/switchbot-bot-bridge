# Sharing server (shared command timing)

A small Python service, run with Docker, that coordinates every device that can press the same physical Bot. **It is required for [Bot Bridge](../bridge/README.md)** (the bridge only accepts Bots added with a sharing code) and for multiple iPhones controlling one Bot. A single iPhone on its own does not need it.

The service listens on `127.0.0.1:8789`. Put it behind an HTTPS reverse proxy you control (nginx, Caddy, Traefik) that forwards `/v1/bots/` to it. Phones and the bridge only talk to it over HTTPS.

Use this option when multiple iPhones control the same physical SwitchBot. Each phone still connects directly by Bluetooth. The optional server coordinates one request at a time per Bot and shares the activity needed for the 45-second wake decision. History, acknowledgments, Bot names, room names, and Bluetooth identifiers stay on each phone.

## Share each physical Bot

Each physical Bot needs one shared record. Every iPhone that controls the Bot links to that same record. Pair the Bot by Bluetooth on each phone as usual.

**Start sharing from the app (recommended).** Requires `BOT_ENROLLMENT_KEY` on the server, plus `BOT_SERVER_PASSWORD_HASH` for password sign-in, see below.

1. Once per iPhone, open **Settings** (gear on the home screen) → **Connect to sharing server**, enter the server address and password, and tap **Connect**. A green **Connected** screen confirms it. The phone keeps a setup token in the Keychain, not the password. Alternatively, open **Use a setup code instead** and paste a code from `setup-code`.
2. On one iPhone, open the Bot's **Details → Shared with other iPhones → Start sharing this Bot**. A **Sharing started** screen offers **Send sharing code**.
3. Send that code privately to the other iPhone, for example with AirDrop. There, open the same physical Bot's **Details → Shared with other iPhones**, paste it under **Join from another iPhone** (or tap the paste button), and tap **Join**. A **Joined** screen confirms it.
4. Repeat steps 2 and 3 for each additional Bot. Don't start sharing a Bot that already has a record; join it instead.

Shared Bots show a **Shared** badge on their home card.

**Create the record from the server instead.** Run `issue` once per Bot (see below) and paste the code on each iPhone under **Join from another iPhone**.

Codes carry access tokens, so send them privately. A phone that is already linked can re-share a Bot's code from the same Sharing screen. Both phones keep their own Bluetooth identifiers and wake preferences.

## Build the image

No prebuilt images are published. Build one from this folder on the server itself (or any machine with Docker), tagging it with the architecture you run it on:

```sh
docker build -t bot-controller-timing:0.6.0-amd64 .
```

Use `0.6.0-arm64` on an ARM host, and set the same tag as `BOT_TIMING_TAG` in `.env`. To build on a Mac for a different server, add `--platform linux/amd64` (or `linux/arm64`) and transfer it with `docker save … | gzip > archive.tar.gz`. The steps below then load that archive.

## Run the Docker image on a VPS

If you built the image on the server, skip the archive steps. Otherwise use the Linux image matching the VPS and copy its `.tar.gz` file, [compose.yaml](compose.yaml), and [.env.example](.env.example) into a dedicated directory. Both image archives load locally with the tags below.

| VPS architecture | Archive | Image tag |
|---|---|---|
| `x86_64` | `bot-controller-timing-0.4.0-linux-amd64.tar.gz` | `bot-controller-timing:0.4.0-amd64` |
| `aarch64` or `arm64` | `bot-controller-timing-0.4.0-linux-arm64.tar.gz` | `bot-controller-timing:0.4.0-arm64` |

On the VPS, print the machine architecture to choose the archive.

```sh
uname -m
```

From the dedicated directory, load the copied archive into Docker. This example uses the x86-64 archive.

```sh
docker load -i bot-controller-timing-0.4.0-linux-amd64.tar.gz
```

Docker now holds the image, so delete the archive and any copied checksum file.

```sh
rm -f bot-controller-timing-0.4.0-linux-amd64.tar.gz SHA256SUMS
```

For a fresh service, create a protected `.env` with generated keys. Substitute `0.4.0-arm64` for an ARM host. This command refuses to overwrite an existing file.

```sh
(umask 077; set -C; printf 'BOT_TIMING_TAG=0.4.0-amd64\nBOT_COORDINATION_KEY=%s\nBOT_ENROLLMENT_KEY=%s\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" > .env)
```

`BOT_COORDINATION_KEY` signs every Bot token. Keep it backed up and unchanged once you've created shared records. `BOT_ENROLLMENT_KEY` is optional and only enables in-app record creation. Leave it out to keep creation on the command line.

To let phones sign in with a password, start the service once, then choose a password of at least 12 characters. The command prompts twice and prints a line to add to `.env`. Restart the service afterwards.

```sh
docker compose exec timing python -m coordination_server.api hash-password
```

The server stores only a scrypt hash. After 5 wrong passwords within 15 minutes, it refuses every sign-in for 15 minutes, including the correct password.

Start the local image and inspect its health. Compose stores SQLite in the named `timing-state` volume, runs a non-root user, and binds the upstream port to host loopback.

```sh
docker compose up -d
docker compose ps
```

In the VPS’s HTTPS reverse proxy, send `/v1/bots/` traffic to the loopback upstream. Replace the forwarded HTTPS headers at the proxy boundary. This example uses Nginx running on the host. [Gunicorn reverse proxy reference](https://gunicorn.org/deploy/) · [Docker Compose services](https://docs.docker.com/reference/compose-file/services/)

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

Print the server setup code for the app. Replace the example URL with the public HTTPS address of the service.

```sh
docker compose exec timing python -m coordination_server.api setup-code --server https://timing.example.com
```

To create a record from the server instead, issue a code once for each physical Bot.

```sh
docker compose exec timing python -m coordination_server.api issue --server https://timing.example.com
```

The setup code lets a phone create new records, but not read or use existing ones. Password sign-in gives a phone the same setup token. To revoke every trusted phone, replace `BOT_ENROLLMENT_KEY` and run `docker compose up -d`. Bot codes stay valid. Changing the password alone stops new sign-ins but leaves already-trusted phones trusted.

To update, load the new archive and delete it, change `BOT_TIMING_TAG` in the existing `.env`, then run `docker compose up -d` from the same directory. Keep the previous image loaded until the new one works, so switching `BOT_TIMING_TAG` back rolls back. Keep the existing key and named volume. When updating to 0.4.0, also copy the new `compose.yaml`, append an enrollment key if `.env` lacks one, and add a password hash as described above.

```sh
printf 'BOT_ENROLLMENT_KEY=%s\n' "$(openssl rand -hex 32)" >> .env
``` The newer image creates the manual-state table next to existing timing records. If migrating a bare-host installation, preserve the original server key and use an SQLite backup to move the database before enrollment. Key rotation invalidates existing codes and tokens.

## Manual state

After someone changes the thermostat by hand, tap **Set state** on the Bot's home card (or **Details → Set state manually**) and choose **It's ON** or **It's OFF**. The app records the time of your entry and confirms with a toast. For a shared Bot it submits the report to the VPS before saving it locally and resets the shared wake timer. Other participating phones read the report when opening Bot details, through **Refresh from other iPhones**, or through **Get Last Command**. For an unshared Bot, the report updates only this iPhone's timer.

The card's **Last known state** shows the newest of the last Bot confirmation and the last manual entry, with its source ("Bot confirmed" or "Set manually"). The last real Bot acknowledgment stays in history and in Details. A manual report sends zero BLE commands. If the server rejects it or the request fails, the app keeps the previous record. **Refresh from other iPhones** recovers a report the server received when its reply was lost. Motor actions from other apps and touches you have yet to record remain outside the timer.

## Live state push to Bot Bridge (server 0.6.0)

Bot Bridge asks the server to watch each shared Bot: it POSTs `/v1/bots/<id>/watch` with `{"cursor": null}` or the 64-character hex `cursor` from its previous reply. The server checks the Bot's manual state and last Bot confirmation about four times a second. It answers as soon as their SHA-256 hash differs from the supplied cursor, or after 20 seconds with the unchanged state. The reply is the usual status JSON plus the new `cursor`, so an iPhone's ON/OFF confirmation reaches the Bridge, and Apple Home, Google Home and Alexa, within about a second instead of the next 30-second poll. Presence updates do not wake a watch.

- The watch is read-only. It needs the same Bot bearer token, never reserves the Bot, and can never trigger a Bot command. A bad token returns 401 and a malformed body returns 400, both before any waiting.
- Each server process admits 8 concurrent watches and answers 503 `watch_capacity` beyond that. Gunicorn now runs 2 workers with 16 threads each (`gthread`, 60-second timeout), leaving threads free for commands and health checks. No database transaction is held while waiting.
- The Bridge keeps its 30-second status poll as a fallback, applies only newer state (it never regresses), stops watching while the computer sleeps, and retries after errors with a 1 s to 30 s backoff.
- Compatibility: older Bridges never call `/watch` and keep working with a 0.6.0 server. The new Bridge treats a 404 from an older server as "no push available", relies on its poll, and retries the watch every 60 seconds, so updating the server later needs no Bridge restart.

## Behavior and failure handling

- The server validates a Bot-scoped bearer token on every request. The client validates HTTPS, rejects redirects, and stores the token in the phone’s Keychain. An enrollment check has no actuation side effect.
- SQLite grants one 90-second reservation per shared Bot. Each iPhone checks the reservation immediately before writing to Bluetooth. Two phones cannot acquire live reservations for the same Bot at the same time. Separate Bot IDs are independent.
- An acknowledged wake tap and the requested action are still separate local attempts. Following a possible write, the server timestamps the completion report. This is conservative because Bluetooth acknowledgment and the network round trip can follow the actual write. It is an activity estimate.
- If the server cannot grant a reservation, the app records **Not sent** for shared actuation. Bluetooth info refresh stays local. A lost completion response can leave the reservation in place until expiry. An abandoned reservation counts as possible activity at expiry. The app preserves any local Bot acknowledgment and surfaces the releases it could not confirm.
- A phone with shared timing turned off uses its local history. Every phone expected to participate must join the same record. A fresh enrollment does not upload old local history.

## Verify

Run the service’s contract and SQLite concurrency tests from this folder.

```sh
python3 -m unittest discover -s coordination_server -v
```

Verification includes nineteen service tests, an earlier loopback HTTPS check with synthetic clients, and proxy-facing container tests on both architectures using fresh and retained volumes. The remote VPS and two-iPhone physical setup remain to be verified.

Once the service is reachable through HTTPS, pair two iPhones with one safe Bot and use the same enrollment. Run one command on the first phone, then run one within 45 seconds on the second. The second phone should skip the wake tap even with an empty local history. Trigger simultaneous requests and verify one write sequence and a **Not sent** result on the other phone. Add a second physical Bot with a different ID and confirm its timing is independent. Then test a failed server connection and verify neither phone actuates the shared Bot while unable to claim it. Use the [physical-device checklist](../docs/physical-device-checklist.md) for the Bluetooth and Shortcut lifecycle cases.

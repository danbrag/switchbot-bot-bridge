# Shared command timing

Use this option when multiple iPhones control the same physical SwitchBot. Each phone still connects directly by Bluetooth. The optional server coordinates one request at a time per Bot and shares the activity needed for the 45-second wake decision. History, acknowledgments, Bot names, room names, and Bluetooth identifiers stay on each phone.

## Enroll each physical Bot

1. Issue **one code per physical Bot** with the server command below. Keep a private mapping between the codes and the physical devices.
2. On the first iPhone, discover and save the physical Bot. Open **History & details → Shared command timing**, paste its code, then tap **Save**. The app verifies the credential against the server.
3. On the second iPhone, discover and save the same physical Bot. On the first phone use **Prepare enrollment code → Share enrollment code** to send the code privately, for example with AirDrop. On the second phone, paste it into **Shared command timing** for the intended Bot and save. The same code can also be used directly from the server.
4. Repeat with a different code for each additional Bot. Both phones keep their own Bluetooth identifiers. Each phone’s wake preferences remain independently configurable.

The code includes the Bot’s scoped access token. The app also accepts the HTTPS address, shared ID, and token individually. Pairing and correct physical selection still happen on the phone.

## Run the Docker image on a VPS

Use the Linux image matching the VPS and copy its `.tar.gz` file, [compose.yaml](../coordination_server/compose.yaml), and [.env.example](../coordination_server/.env.example) into a dedicated directory. Both image archives load locally with the tags below.

| VPS architecture | Archive | Image tag |
|---|---|---|
| `x86_64` | `bot-controller-timing-0.2.0-linux-amd64.tar.gz` | `bot-controller-timing:0.2.0-amd64` |
| `aarch64` or `arm64` | `bot-controller-timing-0.2.0-linux-arm64.tar.gz` | `bot-controller-timing:0.2.0-arm64` |

On the VPS, print the machine architecture to choose the archive.

```sh
uname -m
```

From the dedicated directory, load the copied archive into Docker. This example uses the x86-64 archive.

```sh
docker load -i bot-controller-timing-0.2.0-linux-amd64.tar.gz
```

For a fresh service, create a protected `.env` with a generated key. Substitute `0.2.0-arm64` for an ARM host. This command refuses to overwrite an existing file.

```sh
(umask 077; set -C; printf 'BOT_TIMING_TAG=0.2.0-amd64\nBOT_COORDINATION_KEY=%s\n' "$(openssl rand -hex 32)" > .env)
```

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

Issue a code once for each physical Bot. Replace the example URL with the public HTTPS address of the service.

```sh
docker compose exec timing python -m coordination_server.api issue --server https://timing.example.com
```

To update, load the new archive, change `BOT_TIMING_TAG` in the existing `.env`, then run `docker compose up -d` from the same directory. Keep the existing key and named volume. The newer image creates the manual-state table next to existing timing records. If migrating a bare-host installation, preserve the original server key and use an SQLite backup to move the database before enrollment. Key rotation invalidates existing codes and tokens.

## Manual state

After touching the thermostat manually, open **History & details → Record manual state** and choose the state you observed. The app records the time of your entry. For a shared Bot it submits the report to the VPS before saving it locally and resets the shared wake timer. Other participating phones can read the report when opening Bot details, by selecting **Refresh shared manual state**, or through **Get Last Command**. For an unenrolled Bot, the report updates only this iPhone’s timer.

The card labels a newer manual report **Last recorded state**. The last real Bot acknowledgment stays in history. A manual report sends zero BLE commands. If the server rejects it or the request fails, the app keeps the previous record. **Refresh shared manual state** recovers a report the server received when its reply was lost. Motor actions from other apps and touches you have yet to record remain outside the timer.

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

Verification includes ten service tests, an earlier loopback HTTPS check with synthetic clients, and proxy-facing container tests on both architectures using fresh and retained volumes. The remote VPS and two-iPhone physical setup remain to be verified.

Once the service is reachable through HTTPS, pair two iPhones with one safe Bot and use the same enrollment. Run one command on the first phone, then run one within 45 seconds on the second. The second phone should skip the wake tap even with an empty local history. Trigger simultaneous requests and verify one write sequence and a **Not sent** result on the other phone. Add a second physical Bot with a different ID and confirm its timing is independent. Then test a failed server connection and verify neither phone actuates the shared Bot while unable to claim it. Use the [physical-device checklist](physical-device-checklist.md) for the Bluetooth and Shortcut lifecycle cases.

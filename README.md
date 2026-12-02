# Bot Controller

Local control for **SwitchBot Bot** button pushers, without a SwitchBot Hub or SwitchBot's cloud. Control them from an iPhone over Bluetooth, and optionally from Google Home, Alexa, or Apple Home through a self-hosted Matter bridge.

> **What "no SwitchBot Hub" means:** the iPhone app alone needs no hub of any kind. Voice assistants and home apps still need an always-on computer running Bot Bridge, plus your platform's own Matter hub (an Echo, Nest speaker or display, or HomePod or Apple TV). See [Caveats](#caveats-read-these-first).

The project was built to press a thermostat's buttons. A thermostat's screen sleeps, and the first tap only wakes it, so the project tracks when each Bot last acted and can add a wake tap first.

> **Not affiliated with SwitchBot or Wonderlabs.** "SwitchBot" is a trademark of its owner. This is an independent hobby project that talks to the Bot using its [publicly documented BLE protocol](https://github.com/OpenWonderLabs/SwitchBotAPI-BLE).

## What's in this repository

| Folder | What it is | Runs on | Required? |
|---|---|---|---|
| [`ios/`](ios/README.md) | **Bot Controller**: SwiftUI iPhone/iPad app, Home Screen widget, and Shortcuts/Siri actions. Talks to Bots directly over Bluetooth LE. | iPhone or iPad, iOS 18+ | Yes. You use it to set up and share Bots. |
| [`bridge/`](bridge/README.md) | **Bot Bridge**: Electron menu-bar app that exposes each Bot as a Matter On/Off device. | An always-on Mac or Linux computer within Bluetooth range of the Bots (Windows untested) | Only for Google Home, Alexa, or Apple Home |
| [`server/`](server/README.md) | **Sharing server**: small Python/Docker service that coordinates timing and reservations, so two devices never press the same Bot at once. | Any Linux host with Docker behind HTTPS (for example a cheap VPS) | Only for Bot Bridge or multiple iPhones |
| [`artwork/`](artwork/README.md) | Shared app icon source | n/a | n/a |
| [`docs/`](docs/README.md) | Physical test checklist and release notes | n/a | n/a |

## Which pieces do you need?

| You want… | You need |
|---|---|
| Tap ON/OFF on one iPhone, from the Home Screen widget, or from Shortcuts and automations | `ios/` only |
| Several iPhones controlling the same Bot without double-pressing it | `ios/` + `server/` |
| **"Hey Google…" / "Alexa…" / Apple Home control** | `ios/` + `server/` + `bridge/` **plus a Matter controller hub for each platform** (see below) |

```mermaid
flowchart LR
  subgraph Home["Your home (Bluetooth range)"]
    Bot["SwitchBot Bot"]
    Phone["iPhone<br/>Bot Controller"]
    Mac["Always-on computer<br/>Bot Bridge"]
    Hub["Matter controller hub<br/>(Echo, Nest, HomePod…)"]
  end
  Server["Sharing server<br/>(Docker, HTTPS)"]
  Phone -- BLE --> Bot
  Mac -- BLE --> Bot
  Hub -- "Matter over Wi‑Fi/Ethernet" --> Mac
  Phone -- HTTPS --> Server
  Mac -- HTTPS --> Server
```

## Caveats (read these first)

### Voice assistants and smart-home apps need extra hardware

The iPhone app alone **cannot** add a Bot to Google Home or Alexa. A Bluetooth Bot has no network connection of its own, so something always-on has to relay commands to it. You have two options:

1. **SwitchBot's own Hub** (Hub Mini, Hub 2, Hub 3). This is the official, cloud-based route and doesn't use this project at all. If you already own one, it is the simplest choice.
2. **This project's Bot Bridge**, a local Matter bridge, so commands never go through SwitchBot's cloud. It requires all of the following:
   - **A computer that stays awake, on the network, and within Bluetooth range of every Bot.** It runs daily on an Apple-silicon Mac. Linux x64 and arm64 builds and a headless service mode are included, so a Raspberry Pi or mini PC can host it. These are newer and not yet tested with real Bluetooth; see the [Linux notes](bridge/README.md#linux-notes). A Windows build target is configured but has never been run. A sleeping computer, or a closed MacBook, can't receive commands. See [sleep and lid notes](bridge/README.md#sleep-and-a-closed-macbook-lid).
   - **A Matter controller ("home hub") for each platform you pair with.** Bot Bridge is a Matter device, and each ecosystem only talks to Matter devices through its own hub:
     - **Google Home**: a Matter-capable Google Nest speaker or display, or Google TV Streamer.
     - **Alexa**: an Echo device with Matter support.
     - **Apple Home**: a HomePod or Apple TV set up as a home hub.

     Bot Bridge uses Matter over Wi-Fi/Ethernet, so you **don't** need a Thread border router.
   - **The sharing server.** Bot Bridge only accepts Bots added with a sharing code, so it is required even with a single iPhone. You host it yourself behind HTTPS, which needs a domain or other HTTPS-reachable address.

### Matter certification

Bot Bridge is **not Matter-certified**. It uses the Matter test vendor ID (`0xFFF1`) and test certificates, so:

- Your home app will warn that the device is uncertified. That's expected.
- Some platforms restrict uncertified devices. Google Home, for example, can require a test integration in the Google Home Developer Console that matches the bridge's vendor and product ID (`0xFFF1`/`0x8000`). Check your platform's current rules for test devices.
- Pair the bridge once on the first platform. For each further platform, open a pairing window from the app that already manages the bridge (Matter multi-admin). Don't reuse the original code.

### What "ON" and "OFF" mean

- A Bot has no sensor. The app shows the **last command the Bot acknowledged**, not the actual position of the arm or the state of the device it presses. Pressing the device by hand, or using the official SwitchBot app, isn't detected. Use **Set state** to record what you see.
- ON and OFF send whatever action is stored on the Bot. Configure Switch, Press, or Customized mode in the official SwitchBot app first.
- Home platforms are told **"accepted"** as soon as Bot Bridge starts a command. If the Bot then fails, the voice assistant has already said OK, and the failure only appears in the bridge dashboard and logs. This avoids timeouts, because a full wake-and-press sequence can take over 11 seconds.
- Nothing is automatically retried. A command that might have reached the Bot is recorded as **Outcome unknown**, never repeated.

### Other limitations

- **SwitchBot Bot only.** Curtain, Lock, Plug, and other models aren't supported.
- **Password-protected Bots aren't supported.** The app sends no passwords.
- **Bluetooth range applies everywhere.** The iPhone must be unlocked and near the Bot for widget and Shortcut commands. The computer running the bridge must be near every Bot it controls.
- **No App Store build.** You build and sign the iPhone app yourself with Xcode and an Apple developer account. The widget needs an App Group, which a paid developer account provides. Builds made with a free account expire after 7 days. See [signing](ios/README.md#signing-for-iphone).
- **No published binaries or Docker images.** Build Bot Bridge with `npm` and the server image with `docker build`.
- **This software physically presses buttons.** Test with the Bot detached, or on something harmless, before mounting it on a thermostat, oven, or anything else where an unexpected press matters.

## Quick start

### 1. iPhone app (`ios/`)

You need Xcode 27 or later and an Apple developer team.

```sh
cd ios
open BotController.xcodeproj
```

In Xcode, set your team and override `BOT_BUNDLE_ID` and `BOT_APP_GROUP` with identifiers you own. Then run on your iPhone, tap **Add Bot → Scan for Bots**, and save the nearest one. Full details, tests, and protocol notes are in [ios/README.md](ios/README.md).

### 2. Sharing server (`server/`), for Bot Bridge or multiple iPhones

On a Linux host with Docker:

```sh
cd server
docker build -t bot-controller-timing:0.6.0-amd64 .
(umask 077; set -C; printf 'BOT_TIMING_TAG=0.6.0-amd64\nBOT_COORDINATION_KEY=%s\nBOT_ENROLLMENT_KEY=%s\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" > .env)
docker compose up -d
docker compose exec timing python -m coordination_server.api hash-password
```

Add the printed line to `.env`, run `docker compose up -d` again, and proxy HTTPS `/v1/bots/` to `127.0.0.1:8789`. Then, on each iPhone, go to **Settings → Connect to sharing server**. **Back up `BOT_COORDINATION_KEY`**: it signs every Bot token. See [server/README.md](server/README.md).

### 3. Bot Bridge (`bridge/`), for Google Home, Alexa, or Apple Home

You need Node.js and an Apple-silicon Mac or a Linux computer with BlueZ.

```sh
cd bridge
npm ci
npm test
npm run pack:mac     # or: npm run pack:linux
```

Open `release/mac-arm64/Bot Bridge.app` (on Linux, `release/linux-unpacked/bot-bridge`). Copy a Bot's sharing code from the iPhone app (**Details → Shared with other iPhones**), choose **Add Bot…** in Bot Bridge, and enable **Allow pressing Bots**. Then choose **Show pairing code…** and add it as a Matter device in your home app. See [bridge/README.md](bridge/README.md).

## Thermostat wake tap

Many thermostats ignore the first press while their screen is off. Turn on **Wake thermostat after idle** for a Bot, and every component (iPhone, widget, Shortcuts, and Bot Bridge) sends a single wake tap first, but only when more than 45 seconds have passed since that Bot last acted. It then waits a configurable 1–10 seconds before sending ON or OFF. The sharing server tracks "last acted" across all devices, so a command from Alexa right after one from an iPhone skips the extra tap.

## Privacy

There are no accounts, analytics, or SwitchBot cloud. Bot names, history, and Bluetooth identifiers stay on each device. The sharing server stores only per-Bot timing, short reservations, and the latest manual state. Sharing codes contain access tokens, so send them privately.

## Status

| Component | Tested on | Tests |
|---|---|---|
| iPhone app | iPhone 16 Pro, iOS 27.2, Bot firmware 6.6 | Protocol and coordinator unit tests, simulator UI tests |
| Bot Bridge | Apple-silicon Mac. Commands confirmed from Google Home and Alexa (Echo). Apple Home is untested. Linux builds and starts, with Matter coming online in a Docker smoke test, but hasn't been tested with real Bluetooth. Windows is untested. | 108 Node tests, including simulated Matter |
| Sharing server | Docker on x86-64 Linux behind nginx | 35 Python tests |

See the [physical-device checklist](docs/physical-device-checklist.md) for what has and hasn't been verified on hardware.

## Licensing

- This project is released under the [MIT License](LICENSE).
- Bot Bridge depends on [SimpleBLE](https://github.com/simpleble/simpleble) via `simplejsble`, which uses the **Business Source License 1.1**: free for non-commercial use, and converts to GPL-3.0 after four years. A packaged Bot Bridge includes it, with its license copied into the app's resources. Commercial use of the bridge requires a SimpleBLE license.
- [matter.js](https://github.com/project-chip/matter.js) is Apache-2.0.
- The app icon was generated for this project. See [artwork/README.md](artwork/README.md).

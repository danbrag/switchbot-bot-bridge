# Bot Bridge

Bot Bridge runs on a computer near your Bluetooth SwitchBot Bots. It exposes each saved Bot as a Matter On/Off device for Apple Home, Google Home, and Alexa. The computer must be awake, connected to the network, and within Bluetooth range. It also needs the [sharing server](../server/README.md): Bots are added with a sharing code from the iPhone app.

## Platforms

| Platform | Status | Build |
|---|---|---|
| macOS (Apple silicon) | Used daily; paired with Google Home and Alexa | `npm run pack:mac` → `release/mac-arm64/Bot Bridge.app` |
| Linux (x64, arm64) | Builds and starts. Matter comes online in a container. Not yet tested with real Bluetooth or a home hub. | `npm run pack:linux` → `release/linux-unpacked/bot-bridge`, or `npm run package:linux` for AppImage and `.tar.gz` |
| Windows (x64) | Build target configured, never built or run | `npm run pack:win` / `npm run package:win` (on Windows) |

Reports from Linux and Windows users are welcome.

### Linux notes

- **Bluetooth:** SimpleBLE talks to BlueZ over D-Bus. Install `bluez` and `libdbus-1-3`, make sure `bluetoothd` is running and the adapter is powered (`bluetoothctl power on`), and run Bot Bridge as a user who can reach the system bus.
- **Tray icon:** GNOME needs the AppIndicator extension (`gnome-shell-extension-appindicator`). Without it there's no tray icon; launch the app again to open the dashboard.
- **AppImage:** needs FUSE 2 (`libfuse2`), or run it with `--appimage-extract-and-run`. On distributions that restrict unprivileged user namespaces, such as Ubuntu 24.04, Electron's sandbox may refuse to start. Use the `.tar.gz` build with `chrome-sandbox` set up, or pass `--no-sandbox`.
- **Network:** Matter needs UDP 5353 (mDNS) and UDP 5540 open on the LAN, including IPv6 link-local and multicast. In Docker, use host networking; bridged networking can't be commissioned.
- **Start at login** writes `~/.config/autostart/bot-bridge.desktop`. If you move the AppImage, toggle the setting again.
- **Data and logs:** `~/.config/Bot Bridge/` (`config.json`, `matter/`, `logs/`).

### Headless mode (no GUI)

For a server or Raspberry Pi, `npm run start:headless` runs the same bridge without Electron. It prints the Matter pairing QR code to the log and uses the same data directory as the app (override with `BOT_BRIDGE_DATA_DIR`). Headless mode has no dashboard, so add Bots and change settings by running the desktop app once **on the same machine** (for example in a desktop session), then stop it and start the service. Don't copy a data directory from a Mac: macOS saves each Bot by a CoreBluetooth identifier, while Linux uses its Bluetooth MAC address, and the copied Matter identity would clash with the Mac's pairings.

An example systemd user service:

```ini
# ~/.config/systemd/user/bot-bridge.service
[Unit]
Description=Bot Bridge
After=network-online.target bluetooth.target

[Service]
WorkingDirectory=%h/bot-bridge/bridge
ExecStart=/usr/bin/node dist/headless.js
Restart=on-failure

[Install]
WantedBy=default.target
```

Enable it with `systemctl --user enable --now bot-bridge`, and run `loginctl enable-linger` so it keeps running after you log out.

## Management window

Open **Bot Bridge** normally, or choose **Open Bot Bridge…** in its menu-bar/system-tray menu. The dashboard shows each Bot's last known On/Off state, latest command result, and sharing-server connection. It also provides **Add Bot…**, **Show pairing code…**, **Open logs**, and the pressing, keep-awake, and login settings. It refreshes automatically. With a 0.6.0 or newer sharing server, a state confirmed on an iPhone reaches the bridge, and your home apps, within about a second through a read-only long-poll watch. The bridge also polls every 30 seconds, and with an older server it relies on that poll alone. See [Shared command timing](../server/README.md).

On macOS the Dock icon appears while a window is open, including Add Bot and pairing windows. Closing the last window hides the Dock icon and keeps the bridge running in the menu bar. Clicking the Dock icon or opening the app again brings back the dashboard. Quitting the app stops voice control.

The state is historical evidence: an acknowledged Bot command or a state recorded in Bot Controller. Moving the thermostat manually is not automatically detected.

Each saved Bot has a **Test connection** button. It reads battery and firmware using the saved Bluetooth identity, without pressing anything or changing settings. Use this to check the bridge-to-Bot link independently of a voice assistant. On macOS the bridge restores a saved CoreBluetooth identity after restart; when discovery is needed it uses one continuous six-second scan.

## Add or remove a Bot

1. In Bot Controller on your phone, copy the Bot's sharing code.
2. In Bot Bridge choose **Add Bot…**, check the code, scan for the nearby Bot, and choose its name and wake settings.
3. **Test connection** reads info only. Save the Bot.
4. Enable **Allow pressing Bots** when you want home apps to control the physical Bot.

To remove an added item, choose **Remove…** on its dashboard card and confirm **Remove Bot**. Removal deletes its saved sharing code and Matter endpoint from this bridge, without resetting the bridge's Matter identity or pairings. It does not delete the phone's Bot or change the physical device. Home apps may retain a stale tile that needs to be removed there. You can add the Bot again with its sharing code.

Removal is refused while a command is running. Commands are also refused during endpoint removal; physical operations are never queued behind removal.

## Pair with home apps

For the first home app, choose **Show pairing code…** and scan the QR code or enter its manual code in the home app's Matter accessory setup. A Matter test-certificate warning is expected with this personal build.

For another home app, enable pairing mode from the app that already manages the bridge and use the new code it provides in the second app. The original setup code is not a replacement for opening a multi-admin pairing window. Pair the bridge once per platform; adding or removing a Bot does not require resetting it.

## Sleep and a closed MacBook lid

**Keep awake on power** prevents idle system sleep while the computer is plugged in. The screen may turn off. This setting does not override a MacBook's normal lid-close sleep behavior.

With a closed lid, use Apple's supported external-display setup: external display, power, external keyboard and mouse. Otherwise leave the lid open for this bridge to remain available. Sleeping or powered-off hardware cannot receive Matter commands or send Bluetooth commands. After waking, Bot Bridge resyncs before accepting commands; it does not intentionally queue missed commands for later.

Apple reference: <https://support.apple.com/en-us/102501>
Electron power blocker: <https://www.electronjs.org/docs/latest/api/power-save-blocker>

## Prompt responses for all home platforms

Apple Home, Google Home, Alexa, and every other Matter controller now receive a successful command response as soon as Bot Bridge accepts a live ON/OFF request. This response means **accepted**, not that the Bot or appliance has already completed the action. The bridge starts work immediately; it does not wait for the sharing server, wake tap, wake delay, or Bluetooth acknowledgment before responding to the home platform.

The physical sequence still acquires the shared reservation, checks readiness and lease validity before each write, performs the optional wake operation, checks the real Bot acknowledgment, and releases the reservation. No retries or additional queued commands are introduced. A duplicate request for the same Bot and direction while that command is running shares its existing operation and receives acceptance without an additional physical command or reservation. A different direction or another Bot is refused while busy. An asleep, starting, resyncing, or known Bluetooth-off bridge, a stale endpoint, or endpoint removal still causes immediate refusal.

The dashboard shows the pending direction and waits for Bot confirmation before changing its last known ON/OFF state. Runtime publishes that confirmed state to all home platforms independently of the command response. A later failure remains visible in the dashboard's latest result and the logs; it cannot retroactively change the successful acceptance response already sent to the home platform. Check the dashboard if the appliance did not act even though a voice assistant said OK. A Bot acknowledgment confirms the command, not the appliance's physical state.

Logs distinguish `Matter … accepted` from the later Bot acknowledgment or `failed after acceptance`. Claim time, each Bluetooth operation's duration, elapsed time, and total completion time remain available without sharing codes, pairing codes, or Bluetooth addresses. To verify a new build, issue one safe command from a paired home platform and compare the immediate acceptance log with the later completion. Avoid repeating an action merely because a home app reports an error.

This addresses a suspected timeout in the old behavior, which waited for the complete physical sequence before responding. The sequence can take over eleven seconds after idle. A completed action followed by “not responding” is consistent with a response timeout, but does not prove one.

Amazon documents this class of symptom for cloud smart-home skills, but that article's eight-second limit is **not** a verified timeout for this local Matter integration: <https://developer.amazon.com/en-US/blogs/alexa/device-makers/2020/12/common-issues-in-alexa-smart-home-skills-and-how-to-troubleshoot-them>.

## Build and check

From this folder, run `npm ci`, `npm test`, and the `pack:` script for your platform (`npm run pack` is the macOS default). A packaged build is required for macOS Bluetooth checks; a plain Electron development launch is not a verified Bluetooth environment. No physical Bot movements are needed for dashboard or removal tests.

The Matter tests use memory storage and a simulated network, so they cannot advertise test devices to real home controllers. In an execution sandbox that denies `os.uptime`, the tests require a test-only substitute for that platform clock; production code is unchanged.

For a local packaging environment without network downloads, use the installed Electron distribution:

```sh
npm run build
CSC_IDENTITY_AUTO_DISCOVERY=false ./node_modules/.bin/electron-builder --dir --mac --arm64 --config.electronDist=node_modules/electron/dist
```

This produces an unsigned local build; use your configured signing identity for a normal signed installation. Keep the app's existing user-data directory when upgrading so its Bots, settings, and Matter pairings survive.

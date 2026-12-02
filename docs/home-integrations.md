# Bot Bridge home integrations

Bot Bridge runs on a computer near your Bluetooth SwitchBot Bots. It exposes each saved Bot as a Matter On/Off device for Apple Home, Google Home, and Alexa. The computer must be awake, connected to the network, and within Bluetooth range. Shared timing also requires the configured sharing server.

## Management window

Open **Bot Bridge** normally, or choose **Open Bot Bridge…** in its menu-bar/system-tray menu. The dashboard shows each Bot's last known On/Off state, latest command result, and sharing-server connection. It also provides **Add Bot…**, **Show pairing code…**, **Open logs**, and the pressing, keep-awake, and login settings. It refreshes automatically.

On macOS the Dock icon appears while a window is open, including Add Bot and pairing windows. Closing the last window hides the Dock icon and keeps the bridge running in the menu bar. Clicking the Dock icon or opening the app again brings back the dashboard. Quitting the app stops voice control.

The state is historical evidence: an acknowledged Bot command or a state recorded in Bot Controller. Moving the thermostat manually is not automatically detected.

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

## Alexa acts, then reports “not responding”

A completed action followed by this message is consistent with a response timeout, but does not prove one. The current command waits for shared reservation acquisition, an optional wake tap and delay, the real ON/OFF acknowledgment, and reservation release before returning success to Matter. A four-second wake delay plus two Bluetooth connections can make that slow.

Diagnostic logs now include claim time, each Bluetooth operation's duration, elapsed time, and total completion time. They do not include sharing codes, pairing codes, or Bluetooth addresses. The bridge continues to report success only after the actual ON/OFF acknowledgment; it never reports success just for receiving a request.

To compare paths, issue an Alexa command when the appliance can safely change state, then issue another safe command within 45 seconds (when the wake tap can be skipped). Compare `command timing` lines and the final acknowledgment. Avoid repeating a command that already physically succeeded just because Alexa reported an error.

Amazon documents this class of symptom for cloud smart-home skills, but that article's eight-second limit is **not** a verified timeout for this local Matter integration: <https://developer.amazon.com/en-US/blogs/alexa/device-makers/2020/12/common-issues-in-alexa-smart-home-skills-and-how-to-troubleshoot-them>.

## Build and check

From `bridge/`, run `npm ci`, `npm test`, and `npm run pack`. A packaged build is required for macOS Bluetooth checks; a plain Electron development launch is not a verified Bluetooth environment. No physical Bot movements are needed for dashboard or removal tests.

The Matter tests use memory storage and a simulated network, so they cannot advertise test devices to real home controllers. In an execution sandbox that denies `os.uptime`, the tests require a test-only substitute for that platform clock; production code is unchanged.

For a local packaging environment without network downloads, use the installed Electron distribution:

```sh
npm run build
CSC_IDENTITY_AUTO_DISCOVERY=false ./node_modules/.bin/electron-builder --dir --mac --arm64 --config.electronDist=node_modules/electron/dist
```

This produces an unsigned local build; use your configured signing identity for a normal signed installation. Keep the app's existing user-data directory when upgrading so its Bots, settings, and Matter pairings survive.

# Bot Controller for iPhone

Bot Controller is a native SwiftUI utility for controlling nearby SwitchBot Bots over Bluetooth LE. Each saved Bot shows the last acknowledged ON or OFF command, its timestamp, and any newer uncertainty about what happened. Commands use the action already saved on the Bot. Optional button labels describe that Bot’s setup, such as “Double press” or “Single press.”

The project targets **iOS 18 and later**, on iPhone and iPad. iOS 18 is the requested baseline. The project uses compatibility declarations for newer App Intents APIs and builds with Xcode 27 or later. It uses Apple frameworks and ships without third-party dependencies.

## Build and run

The checked-in Xcode project is ready to open. XcodeGen is only needed when editing `project.yml`, which owns targets, settings, and the generated plists. Run commands from the `ios/` folder.

Open the project using the selected Xcode installation.

```sh
open BotController.xcodeproj
```

List installed Simulator runtimes and devices so you can select a destination available on your Mac.

```sh
xcrun simctl list devices available
```

Build and run the mock-backed and protocol test suite on an iOS 27.0 simulator. Substitute a destination from the previous command if needed.

```sh
xcodebuild -project BotController.xcodeproj -scheme BotController \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.0' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```

Compile the release configuration for physical iOS devices without development signing or installation.

```sh
xcodebuild -project BotController.xcodeproj -scheme BotController \
  -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

Regenerate after editing the authoritative project configuration.

```sh
xcodegen generate
```

The SwiftUI previews and Debug launch argument `--simulate` show fixture devices and use an isolated temporary store. Add `--empty` to exercise discovery from an empty simulation. Simulated buttons and Shortcuts cannot control a physical Bot on behalf of the simulation. A normal run uses CoreBluetooth.

### Signing for iPhone

1. Select the **BotController** target in Xcode and choose your development team in **Signing & Capabilities**. Connect and unlock an iPhone with Developer Mode enabled. Select that phone as the run destination.
2. Choose a bundle identifier you control by setting the user-defined `BOT_BUNDLE_ID` (the app uses it, the tests append `.tests` and `.uitests`, and the widget extension appends `.widget`), for example `xcodebuild ... BOT_BUNDLE_ID=com.yourname.botcontroller BOT_APP_GROUP=group.com.yourname.botcontroller`. Do not override `PRODUCT_BUNDLE_IDENTIFIER` on the command line, which would hit every target. Set `BOT_APP_GROUP` to the App Group your team provisions, and provision the widget identifier with the same group. The committed `com.example.botcontroller` and `group.com.example.botcontroller` are placeholders. Configure the App Groups capability and confirm that the signed provisioning profile includes the same group. Keep any saved local team or identifier overrides outside committed source.
3. Run the target. If the device build reports **History unavailable**, check the App Group entitlement and `BotControllerAppGroup` value in the built bundle. A configured group must open successfully for commands to be enabled. An unsigned simulator build uses its application-support directory.
4. On a development team without App Groups, foreground testing can use app-private storage. In the local checkout remove the App Groups capability and clear `BOT_APP_GROUP` for the active configuration. The app and its current intent declarations share the main target. 

For setup, tap **Add Bot**, **Scan for Bots**, and allow Bluetooth. Select the candidate nearest to you and save a name. Setup checks the service, writable characteristic, and notification subscription without an action write. In the Bot's **Details**, tap **Refresh info** to read battery and firmware. If the operating system changes a peripheral identifier, use **Reconnect Bot** and select the same physical Bot to preserve the saved app ID and history.

### Home Screen widget and storage migration

Add the **Bot** widget (small or medium), long-press it, choose **Edit Widget**, and pick a saved Bot. It shows the last known state with its age and source, a pending command, any failed or uncertain latest result, and separate **On** and **Off** buttons. The buttons run in the app process (the shared intent is a `LiveActivityIntent`), so Bluetooth, the operation lock, and shared-server timing behave as they do for Shortcuts. Commands still require an unlocked iPhone.

**Live shared state.** While the app is in the foreground it reads every shared Bot's state from the timing server once, then keeps a read-only watch per Bot (server 0.6.0 long-poll, falling back to polling every 30 s on older servers, with 1 s to 30 s backoff on errors). Changes made by Alexa, Google Home, the Mac bridge, or another phone appear on the list without opening a Bot, and pull-to-refresh on the device list reads them immediately. Watching never sends a Bot command, and stops when the app leaves the foreground. The widget fetches a shared Bot's server state each time its timeline refreshes (requested every 15 minutes, subject to iOS budgets; hourly for unshared Bots) and falls back to stored data if the server is unreachable.

**Keychain group.** So the widget can read access tokens, they are stored with the App Group as the Keychain access group (`BOT_APP_GROUP`). On launch the app copies tokens saved by older builds into the group, verifies the copy, and only then deletes the old item. If the group is refused (for example an unsigned simulator build) the old item is kept and used.

The widget reads the store from the App Group container, so builds with a non-empty `BOT_APP_GROUP` keep it at `<group container>/BotController`. On first launch after upgrading from a build that used app-private storage, the app copies `devices.json` into the group, never overwrites an existing group file, and renames the old file to `devices.json.migrated` as a backup. Unsigned simulator builds use the group container when it exists and app support otherwise.

## Command behavior

- ON, OFF, and the separately confirmed PRESS action send the wire commands listed below. PRESS can move the arm and may behave differently in different modes. Info uses a read-only vendor command. Settings, firmware, and custom tap timing are managed separately in the official app.
- A Bot notification with status `0x01` and the expected packet shape acknowledges a command. History records acknowledgment of the request. Physical position, motor completion, thermostat state, and actions performed outside this app are unknown.
- A timeout, disconnect, malformed notification without a later valid response, or cancellation after a possible write is **Outcome unknown**. A connection-stage failure is **Not sent**. A valid rejection is recorded separately. The app never automatically repeats an actuation.
- Later info and failures leave the previous ON/OFF acknowledgment intact. A newer uncertain actuation or acknowledged PRESS stays visible through info refreshes. A new verified ON or OFF becomes the latest acknowledgment. Snapshot age of 24 hours or more is labeled **Stale**. Dismiss a command warning using its X. The associated attempt, saved direction, and Shortcut result remain available.
- Password-protected Bots are unsupported. Authentication indicators or verified rejection codes produce a clear message. The app sends no passwords and makes no security changes.

| Action | Request | Example response |
|---|---|---|
| Info | `57 02` | `01 64 42 64 00 00 00 63 00 20 00 00 00` |
| ON | `57 01 01` | `01 48 80` |
| OFF | `57 01 02` | `01 48 40` |
| PRESS | `57 01 00` | Vendor documents `01 FF 00` in normal press mode |

Info displays battery byte 1, firmware byte 2 divided by 10, strength byte 3, and raw mode byte 9. Action reply bytes after status remain raw. The supported interface is service `cba20d00-224d-11e6-9fb8-0002a5d5c51b`, write `cba20002-224d-11e6-9fb8-0002a5d5c51b`, and notify `cba20003-224d-11e6-9fb8-0002a5d5c51b`.

### Thermostat wake setting

**Wake thermostat after idle** is offered when adding a Bot and in the Bot's **Details**. It starts off. Enable it only after observing which command makes that Bot tap once. You can choose the separate PRESS command or the stored OFF action for a Bot whose OFF has been verified as a single tap.

With the setting enabled, a request for ON or OFF sends the selected wake tap when more than 45 seconds have passed since a possible action write, including the first request. It then waits four seconds by default after the acknowledged wake operation before sending the requested action. Adjust **Wait after wake** from 1 to 10 seconds in the Bot's **Details**. Both writes have their own acknowledgments and history records. A failed or uncertain wake stops the sequence. Only the acknowledged requested ON or OFF updates the last direction. Info and standalone PRESS never add a wake tap. The same rules apply to actuation through Shortcuts.

By default, the timer estimates idle time from writes recorded on this iPhone, including its Shortcuts. The optional shared timing service also accounts for writes from participating iPhones. The official SwitchBot app and unreported manual touches are outside both timers. After a manual touch, tap **Set state** on the Bot's home card to save the observed ON/OFF and reset timing without moving the Bot. The documented Bot status bit and device clock do not identify the time of its last action. An extra tap can act on a thermostat whose screen is already awake. On the tested firmware 6.6 Bot, PRESS produced the same two taps as ON and returned rejection `0x05`. Its independently verified single-tap OFF is available as an explicit per-Bot option. Automated wake remains off until a method is selected. [SwitchBot Bot BLE reference](https://github.com/OpenWonderLabs/SwitchBotAPI-BLE/blob/latest/devicetypes/bot.md) · [SwitchBot Customized Mode](https://support.switch-bot.com/hc/en-us/articles/8702912560407-What-can-the-Bot-do-under-the-Customized-Mode)

### Discovery and compatibility

The vendor documented a transition from service-data UUID `000D` and company `0x0059` to `FD3D` and `0x0969` starting with Bot firmware 6.4. CoreBluetooth supplies service data under a UUID key. The model is the low seven bits of its first byte. The parser requires Bot model `0x48` and the documented service-data length, with the current and legacy keys accepted. A matching little-endian manufacturer prefix is recognized when provided. Missing names and missing or variant manufacturer data are tolerated given a Bot service-data match. Manufacturer data alone cannot identify a Bot. Older advertising modes without Bot service data and other SwitchBot models are outside supported discovery. This compatibility is based on protocol sources and synthetic advertisement dictionaries. Capturing the advertisement on an iPhone is part of the physical checklist. [SwitchBot BLE migration and protocol](https://github.com/OpenWonderLabs/SwitchBotAPI-BLE/blob/latest/README.md) · [Bot BLE reference](https://github.com/OpenWonderLabs/SwitchBotAPI-BLE/blob/latest/devicetypes/bot.md)

Each operation connects on demand, discovers the expected service and both characteristics, confirms notification subscription, and optionally writes with response. The coordinator uses the application notification and successful GATT write completion before claiming an acknowledgment. The Bot provides no correlation ID. The transport limits attribution to a single fresh connection and one request, ignores notifications outside the write window and rejects malformed or mismatched replies. There is no way to prove the origin of an identically shaped unsolicited packet once the write window is open.

## Shortcuts

In Shortcuts, add **Turn Bot On**, **Turn Bot Off**, or **Get Last Command** from Bot Controller, then pick a saved Bot. The intent uses the Bot’s stable app ID, shared command coordinator and history. A renamed Bot keeps its selection. Removed devices fail with a missing-device message.

ON and OFF request background execution in the main app and require local device authentication. A command reports success only after the Bot acknowledges it and the app saves the result. If the background session cannot reach the Bot and neither a wake tap nor a command could have been sent, the Shortcut offers the device card as a manual fallback. Any possible write prevents an automatic repeat. **Get Last Command** reads this iPhone’s stored acknowledgment and any physical uncertainty without starting Bluetooth. Interactive widgets and Control Center controls are deferred. [Apple App Intents runtime settings](https://developer.apple.com/documentation/appintents/configuring-the-runtime-behavior-of-your-app-intents) · [CoreBluetooth background processing](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)

## Multiple iPhones

Set up [shared command timing](../server/README.md) if more than one iPhone controls a physical Bot. Each physical Bot has its own server-issued ID and access token. Discover that Bot on each phone, then paste the same enrollment code into that Bot’s settings. Both in-app actions and Shortcuts check shared activity and reserve the Bot before writing. The shared server stores timing, reservations, and the latest manual report. The acknowledgment displayed by the app remains this iPhone’s local history.

## Data and privacy

The app works locally over BLE and requires no user account, analytics, subscription, or hub. Devices enrolled in optional shared timing contact only the configured HTTPS service for coordination. Bot records stay in the app’s local container, or the configured shared App Group, with first-unlock file protection and exclusion from device backups. They include the local CoreBluetooth identifier, user labels, last acknowledged direction, up to 40 completed attempts per Bot, app/Shortcut origin, optional timing and raw reply, and last info snapshot. Removing a Bot deletes its history. Device identifiers and logs belong outside version control.

The store uses a cross-process operation lease and a separate exclusive state lock around atomic replacements. It persists a prepared attempt and then a possible-write marker before BLE submission. An interrupted prepared attempt recovers as **Not sent**. An interrupted marked attempt recovers as **Outcome unknown** after the abandoned operation lease is released. A read-side process never recovers an in-flight command whose lease is held.

The transport boundary can support a future authenticated LAN bridge. A bridge would require a reachable awake Mac running Bleak with launchd, or a Linux host, plus authenticated requests, per-device serialization, request IDs, idempotency and authoritative shared history. Matter integration is a separate future investigation.

## Verification

Initial verification used Xcode 27.2. The unsigned Release build compiled for generic iOS. All 29 protocol and coordinator tests passed on iOS 27.0 and 26.5 simulators. Simulator UI verification on iOS 27.0 covers discovery, saving, wake selection, actuation, history, the PRESS confirmation, dismissing a warning, and manual state entry. The App Intents metadata contains all three actions. An iOS 18 runtime was unavailable for execution.

A signed app-private Debug build ran on an iPhone 16 Pro with iOS 27.2.1. The physical Bot was discovered and read as firmware 6.6 with 100% battery. The tester observed the stored ON motion, a single OFF tap, and the saved OFF acknowledgment after relaunch. Shortcuts returned the saved OFF and timestamp. The tester also confirmed a command ran from Shortcuts while Bot Controller stayed in the background on the unlocked iPhone. A physical wake test using the single-tap OFF action and a four-second pause produced the expected wake tap and ON motion, and recorded acknowledgments for both. The physical checklist contains the separate latency measurements and remaining tests. The App Group build requires a matching provisioning profile.

See the [physical-device checklist](../docs/physical-device-checklist.md) for release gates, lifecycle tests, and separate latency measurements. [SwitchBot Customized Mode](https://support.switch-bot.com/hc/en-us/articles/8702912560407-What-can-the-Bot-do-under-the-Customized-Mode) · [Apple Human Interface Guidelines, Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)

# Physical iPhone and Bot checklist

**Release decision: GO for foreground use with the tested Bot and app-private build. NO-GO for broader physical or integration claims.** The December 1, 2026 foreground smoke test used an iPhone 16 Pro on iOS 27.2.1, Bot firmware 6.6, and the locally signed 0.1.0 Debug build with app-private storage. The tester observed the motion and checked the app after relaunch. The iPhone’s persisted diagnostics confirmed status `0x01` for the recorded info, ON, and OFF commands. App Group provisioning remains open.

For additional runs, record the iPhone model, iOS version, app build, Bot model and firmware, and whether the test used a detached Bot. Use PASS, RECHECK, OWNER, BLOCKED, or N/A for each row. Keep identifiers and private raw captures outside source control. Prefer a detached Bot or a setup where the arm can move safely. Observe motion directly. Leave thermostat configuration, Bot firmware and saved sequences as they are.

## Foreground

| Check | Procedure and expected observation | Result |
|---|---|---|
| First launch and permission | On a fresh install, scan and grant access. Reinstall or reset permission if needed to test denial, then restore access in Settings. Try radio off and confirm the app reports the difference and disables sending. | RECHECK. Permission granted on the tested phone. Denial and radio off remain open. |
| Current advertisements | Scan close to the Bot. Before saving, expand **Bluetooth advertisement** and check model `H`, key `FD3D`, and the detected company. Record whether the candidate arrived with a name and which company ID was reported. Verify the add flow saves only the intended nearby Bot. | RECHECK. Discovered and saved the intended Bot on iPhone. Specific advertisement fields were not recorded. |
| GATT and setup | Verify and save. Check service, with-response write, and the notify characteristic. Observe the arm throughout verification. It should remain still. | PASS. Saved through the GATT verification flow. |
| Info | Refresh info through Details. Observe that the arm remains still. Record battery, firmware, raw mode, notification outcome and both latency measures. | PASS. Battery 100%, firmware 6.6, motor strength 100%, raw mode `0x20`. Last acknowledged ON/OFF showed **Not yet**. |
| ON | Send exactly once. Observe the number of mechanical taps and note the acknowledgment separately. The supplied custom ON sequence is two taps. | PASS for the stored ON motion. The tester confirmed the custom motion on iPhone and the history recorded acknowledgment. |
| OFF | Send exactly once. Directly observe whether the configured single tap occurs. Check that ON remains the acknowledged command until the OFF reply is accepted. | PASS. The tester explicitly observed one tap, and the history recorded OFF. |
| PRESS | If safe, send from Details. Check whether the selected Bot moves and whether the app retains its last ON/OFF while showing that physical state may have changed. A mode-specific rejection is a valid observation. | PASS for the diagnostic check. The tester saw two taps on the tested customized Bot. The iPhone recorded rejection `0x05` and retained the last acknowledged OFF. PRESS is unsuitable as this Bot’s single-tap wake action. |
| Wake after idle | For a Bot with a verified single-tap command, enable the setting in the Bot's **Details**. Observe ON/OFF once within 45 seconds of a write and once after more than 45 seconds. Confirm one wake tap followed by the requested sequence only after idle. Inspect two independent acknowledgments in history. Turn the setting off and confirm direct actions. | RECHECK. On the tested Bot, wake using OFF received `0x01`. A one-second wait produced an ON busy reply (`0x03`). With the four-second setting, the tester observed the expected motion and both wake and ON received `0x01`. Physical threshold and OFF sequence coverage remain open. |
| Persistence | Force-close after a known completed command, relaunch, and compare direction, timestamp, history, and snapshot. Rename and reconnect the same physical Bot. Check that its saved Shortcut choice continues to resolve. | RECHECK. The tester confirmed OFF persisted after force-close and relaunch. Physical rename, reconnect, and Shortcut resolution remain open. |
| No write when unreachable | Move out of BLE range before tapping. Check **Not sent** and the prior acknowledgment. | OWNER |
| Unknown after a possible write | With a safe detached setup, interrupt BLE or terminate the process while a write is awaiting acknowledgment, if reproducible. Confirm **Outcome unknown**, preserved previous direction, and no retry. Do not force a claim if timing is too narrow to reproduce. | OWNER |
| Rapid repeat | Rapidly tap with a safe detached Bot. Check a single command during an in-flight operation, including if another device is selected. | OWNER |
| Multiple devices | Save two Bots, verify that selection and history are independent, then remove a spare record after checking its Shortcut response to removal. | OWNER |
| External changes | Perform a mechanically safe manual action or official-app command. Confirm the last acknowledged command stays unchanged and no actual state is inferred. | OWNER |
| Accessibility | Inspect both palettes, largest Dynamic Type, VoiceOver reading and action labels, and Reduce Motion. Verify separate ON/OFF hit targets and accessible busy and uncertainty messaging. | OWNER |

## Shortcuts

Run after the foreground checklist passes. In each lifecycle state use Turn Bot On and Turn Bot Off only when the arm can safely move and someone can observe it. Compare the Shortcut output, motion and persisted history. Check **Get Last Command** without expecting a connection.

**Get Last Command** returned the saved OFF acknowledgment and timestamp on the test iPhone. With the original foreground Shortcut build, the tester ran OFF after idle and saw a wake tap followed by OFF. The tester then ran ON immediately and confirmed that it skipped the wake tap. The updated actions request background execution. Record the observed app presentation, physical motion and history for each state.

| Starting state | Pass condition | Result |
|---|---|---|
| Unlocked, Shortcuts visible | Bot Controller stays in the background if iOS and Bluetooth allow it. The saved Bot acknowledges once and history records the Shortcut source. | PASS. The tester confirmed the updated Shortcut ran without opening Bot Controller on the unlocked iPhone. |
| Background | Run from another app or a system entry point. Check the same expected result. | OWNER |
| Suspended | Repeat after Bot Controller has been idle. A connection failure before any possible write can offer the device card as a manual fallback. | OWNER |
| Locked | Observe the system’s local authentication and whether a handoff can proceed after unlock. A failure should be visible. | OWNER |
| Force-quit | Observe whether iOS launches the action in the background or returns a failure. Check history before choosing any further action. | OWNER |
| Widgets / Control Center | Run separate tests once these integrations exist. | N/A |

## Record latency

Read timings by expanding the attempt in **Details → Command history**.

| Measurement | Boundary | Historical Mac evidence |
|---|---|---|
| BLE connection | CoreBluetooth connect request to connection callback. Discovery, subscription, and any scan wait are outside this interval. | 2.47 s info, 3.54 s ON, 5.10 s OFF |
| Write to Bot reply | With-response write submission to a valid application notification. | Approximately 62 ms for each |
| Physical movement | Direct observation or independent measurement of motion. | ON double tap observed. OFF configured for a single tap. PRESS untested in that setup. |

The Mac observations came from the supplied project specification. The Mac script’s five-second artificial wait was outside the measurements.

### iPhone sample, December 1, 2026

| Action | Acknowledged attempts | BLE connection | Write to Bot reply |
|---|---:|---:|---:|
| Info | 1 | 1,741.3 ms | 56.8 ms |
| ON | 4 | 203.8–905.9 ms | 52.8–61.1 ms |
| OFF | 7 | 141.4–1,031.1 ms | 53.1–83.0 ms |

The sample comes from the iPhone app’s saved foreground history. Timing ends at the connection callback or application reply, respectively. Record mechanical motion separately.

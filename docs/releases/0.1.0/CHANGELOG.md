# Bot Controller 0.1.0

Initial local implementation. Adds nearby Bot discovery, verified GATT setup, separate ON/OFF and PRESS actions, info and diagnostics, persistent acknowledgments with failure recovery, and app-target Shortcuts actions. See the [physical-device checklist](../../physical-device-checklist.md) for hardware and lifecycle release gates.

Per-Bot thermostat wake setting offered during setup. Supports a verified single-tap command, separate wake history, adjustable wake delay, an updated PRESS confirmation, and dismissible command warnings.

Background Shortcut actuation and optional shared timing for multiple iPhones using a per-Bot HTTPS reservation and activity service.

Manual ON/OFF reports, shareable per-Bot enrollment codes, and portable Docker images for the coordination service.

In-app shared Bot creation: a one-time server setup code per iPhone and a **Create shared record** button, enabled by an optional server enrollment key.

Password sign-in: **Add server** exchanges the server password for the setup token. The server keeps a scrypt hash and pauses sign-in after repeated wrong passwords.

UI overhaul: home cards show **Last known state** with a **Set state** button and a **Shared** badge; app-wide **Settings** holds the sharing-server connection; Bot **Details** is reorganized with a separate command history; guided sharing screens confirm each step, and toasts confirm actions.

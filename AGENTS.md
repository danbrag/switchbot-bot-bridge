# Bot Controller

- Build the local-first SwiftUI app with the shared BotController scheme. Regenerate the checked-in project with XcodeGen when `project.yml` changes.
- Keep wire parsing pure, serialize Bluetooth operations, and persist the possible-write marker before submitting a command.
- Keep physical, simulated, and historical evidence distinct. Use a detached or otherwise mechanically safe Bot for actuation testing.
- Keep personal identifiers, local logs, and signing credentials out of source. No remote publication without the owner's permission.

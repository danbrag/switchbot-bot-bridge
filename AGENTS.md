# Bot Controller

The repository has three components: `ios/` (SwiftUI iPhone app and widget), `bridge/` (Electron Matter bridge), and `server/` (optional shared timing service).

- Build the iPhone app from `ios/` with the shared BotController scheme. Regenerate the checked-in project with XcodeGen when `ios/project.yml` changes.
- Bridge: `cd bridge && npm ci && npm test`. Server: `cd server && python3 -m unittest discover -s coordination_server`.
- Keep wire parsing pure, serialize Bluetooth operations, and persist the possible-write marker before submitting a command.
- Keep physical, simulated, and historical evidence distinct. Use a detached or otherwise mechanically safe Bot for actuation testing.
- Keep personal identifiers, server addresses, local logs, and signing credentials out of source.
- If a parent workspace provides its own `AGENTS.md` or handoff file, follow it too and record this repository's Git state separately.

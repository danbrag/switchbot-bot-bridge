# Bot Controller

- Build the local-first SwiftUI app with the shared BotController scheme. Regenerate the checked-in project with XcodeGen when `project.yml` changes.
- Keep wire parsing pure, serialize Bluetooth operations, and persist the possible-write marker before submitting a command.
- Keep physical, simulated, and historical evidence distinct. Use a detached or otherwise mechanically safe Bot for actuation testing.
- Keep personal identifiers, local logs, and signing credentials out of source. No remote publication without the owner's permission.
- When working in the SwitchBot Home workspace, follow the [workspace agent instructions](../../AGENTS.md) and use the shared [handoff](../../HANDOFF.md) to save and resume checkpoints. Record the app checkout and its Git state separately from the workspace.

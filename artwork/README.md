# App icon

`app-icon-master.png` is the shared artwork for Bot Controller on iPhone and Bot Bridge on Mac and Windows: an ivory button-pushing device, blue button, orange actuator and navy background. The artwork was generated for this project with OpenAI image generation.

From `bridge`, run `npm run icons:app` on macOS to regenerate:

- `ios/BotController/Assets.xcassets/AppIcon.appiconset/BotIcon.png`: opaque 1024px square; iOS applies its own mask.
- `bridge/assets/icon.icns`: standard Mac resolutions through 1024px, with a rounded tile and transparent margins.
- `bridge/assets/icon.ico`: Windows sizes 16, 24, 32, 48, 64, 128 and 256px.
- `bridge/assets/icon.png`: 1024px desktop icon for Electron windows and development Dock use.

The export script uses macOS AppKit and writes the ICNS and ICO containers directly; generated assets are checked in so packaging on Windows does not require macOS. `npm run icons` separately regenerates the monochrome Mac menu-bar icons.

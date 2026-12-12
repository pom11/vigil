# vigil

Local-first viewer for **Hikvision** and **Axis** IP cameras and recorders, for the
terminal, macOS and iOS. Open source (MIT). No cloud, no account, no telemetry.

- `vigil`: add and probe devices, take snapshots, follow events, and watch live video
  **inside the terminal**, one camera or a whole wall (iTerm2, Ghostty, kitty, WezTerm,
  tmux).
- **Vigil for macOS**: a menu bar app with wall windows and floating
  picture-in-picture windows.
- **Vigil for iOS**: the same app on iPhone and iPad.

vigil talks to the devices' own APIs (Hikvision ISAPI, Axis VAPIX) and to RTSP
directly. It is read-only toward devices; PTZ is the only opt-in write. Credentials
live only in the system Keychain.

**Status:** planning. See the [design](docs/design/2026-12-12-vigil-design.md), the
[superplan](docs/plans/2026-12-12-vigil-superplan.md) and the
[landscape research](docs/research/2026-12-12-landscape.md).

Built on [IPCamKit](https://github.com/steelbrain/IPCamKit) (RTSP) and VideoToolbox.
Sibling project: [gateclerk](https://github.com/pom11/gateclerk).

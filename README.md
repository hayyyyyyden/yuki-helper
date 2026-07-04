<p align="center"><img src="https://meetyuki.app/helper-icon.png" width="120" alt="Yuki Helper icon"></p>
<h1 align="center">Yuki Helper</h1>
<p align="center"><strong>meet Yuki — never code alone.</strong></p>
<p align="center"><a href="https://meetyuki.app">meetyuki.app</a></p>

---

The Mac menu-bar helper for [Yuki](https://meetyuki.app). It watches your
coding agent locally and shares only its coarse status — working / waiting /
idle — with your own devices. This is the only part of Yuki that can see your
agent's data, so it's open source: don't trust the claims below, read the code.

## The key facts

- **Everything is read locally.** The Helper tails your agents' session logs
  on your Mac (`~/.claude/projects/**.jsonl` for Claude Code,
  `~/.codex/sessions/**` for Codex) and receives Claude Code hook pings on
  loopback. None of that content goes anywhere.
- **Only six coarse fields ever leave:** `state`, `activity`, `agentKind`, an
  opaque `sessionId`, `timestamp`, event `id`. Never code, prompts, paths,
  file contents, or command output. The wire model is
  [HelperKit.swift](helper-mac/Sources/HelperKit/HelperKit.swift) — there is
  no field that could carry anything else.
- **No server of ours.** On your LAN, devices connect straight to the Helper
  (WebSocket on `127.0.0.1:37420`, Bonjour `_yuki._tcp`). Off-LAN, the status
  is written to **your own iCloud private database** — by Apple's design the
  container owner cannot read it. Writer:
  [CloudKitPublisher.swift](helper-mac/Sources/YukiHelperApp/CloudKitPublisher.swift)
  (`privateCloudDatabase`, four fields). The client app isn't in this repo —
  it doesn't need to be for this audit: everything it could ever receive is
  the six fields above, and any WebSocket client can watch the same stream.
- **Why iCloud pairing: so you never type a token.** The Helper generates a
  random credential (derived from nothing of yours), rotates it on every
  launch, and puts it in that same private database; devices on your Apple ID
  pick it up and the LAN handshake just works. A one-time 6-digit code is the
  manual fallback, and only credential **hashes** are stored on the Mac.
  Source: `rotateAutoPairToken` in
  [PairingManager.swift](helper-mac/Sources/YukiEngineKit/PairingManager.swift),
  `publishLANCredential` in CloudKitPublisher.swift.
- **Why Claude Code hooks:** "waiting for your permission" is invisible in the
  transcript — the tool line is written *before* the prompt, then nothing —
  so a journal-only Helper would show `working` while your agent sits blocked.
  A tiny loopback POST from a hook is the only reliable signal. Hooks are
  merged into `~/.claude/settings.json` without touching yours; the menu
  toggle or `--uninstall` removes them completely. Rationale:
  [HookInjector.swift](helper-mac/Sources/YukiEngineKit/HookInjector.swift).
- **Two reversible installs, nothing else:** a login item (`com.yuki.helper`)
  and the hooks above. `--uninstall` removes both.
- **No analytics, no accounts, no third-party code.**
  [Package.swift](helper-mac/Package.swift) declares zero external
  dependencies — Apple frameworks only. Grep the tree for `analytics`,
  `telemetry`, `sentry`, `firebase`: no hits. Watch its traffic: loopback/LAN
  frames and Apple CloudKit, nothing else.

## Build & test

```sh
cd helper-mac
swift build
swift test
scripts/build-helper-app.sh   # from repo root → dist/Yuki Helper.app
```

An unsigned dev build runs everything except CloudKit publishing and
auto-pairing — those are gated on the iCloud code-signing entitlement. LAN
pairing with the 6-digit code still works: point your Yuki app at a
self-built Helper and it behaves exactly like a shipped one.

## Verify a shipped build

The DMG on [meetyuki.app](https://meetyuki.app) and on this repo's Releases
is the same file — the site's download button points straight at the latest
Release, whose notes carry the **SHA-256**:

```sh
shasum -a 256 YukiHelper.dmg   # must match the published hash
```

The app inside is Developer ID-signed (team `YP5V93UU2T`) and notarized:

```sh
codesign -dv --verbose=2 "/Applications/Yuki Helper.app"
spctl -a -vv "/Applications/Yuki Helper.app"
```

Building from this source produces the same app **minus the signature** —
the signature is the one step you can't reproduce, by design: it proves who
shipped a build, while the published hash proves what you downloaded is that
build. Bit-for-bit reproducible builds are a goal, not a claim we make yet.

## License

[Apache 2.0](LICENSE) — use, copy, modify, redistribute the code,
commercially or not. The license covers the **code only**: the Yuki name,
character, and visual identity are not licensed (§6), so don't present a
modified build as an official Yuki release. Saying your project *works with*
Yuki is of course fine.

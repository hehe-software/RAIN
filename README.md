# Rain for Mac

Rain is a native macOS browser written in Swift on AppKit, SwiftUI and WKWebView. It blocks ads and trackers by default with bundled filter lists, keeps tabs in a sidebar organized by spaces and profiles, and puts the page in the center of the window. The code is licensed under the MPL-2.0.

## What it does

- Toolbar with back, forward, a centered address field and share, downloads, new-tab and tab-list buttons. Typing in the field suggests addresses, searches, open tabs, spaces, favorites, history entries and commands.
- Sidebar tabs: an Essentials grid (up to 12 per profile), pinned tabs that reset to their pinned address on close, and normal tabs grouped by space. Spaces have a name, color, symbol and profile; switch with ⌃1–⌃0, ⌥⌘←/→, the footer or a swipe. One window per space.
- Profiles, each with its own website data, history, bookmarks and Reading List.
- Private windows with a non-persistent data store. Private browsing never enters history, the session file or the library.
- Session restore of windows, spaces, tabs, pins, Essentials and splits.
- Start page with Favorites, a Shields report, Reading List, suggestions, recently closed tabs, an optional Playlist shelf, a background image and an Edit popover to reorder or hide sections.
- Shields: EasyList and EasyPrivacy compiled to WebKit content rules, plus cosmetic filtering, scriptlet injection, a native request bridge, fingerprinting protection, Global Privacy Control and per-site cookie blocking. A toolbar popover shows the per-page block count and the site's settings; changes reload the page. Filter lists refresh in the background and a signed resources feed can update scriptlets.
- Reader view (Readability and DOMPurify in a script-free overlay) with theme, font and size settings, and a per-site text size.
- Downloads through `WKDownload` with a Downloads window, per-site permission prompts, cancel, retry and error states.
- Reading List, Bookmarks and History windows scoped to the current profile, with search and Clear History. Settings has Clear Website Data.
- Playlist: media detected on a page can be added to a list, organized in folders and queued to play in a native player window with shuffle, repeat and a sleep timer.
- Media control in the sidebar: title, play/pause, mute, Picture in Picture and go-to-tab for media playing in any tab.
- Split view with two to four panes in side-by-side, stacked and grid layouts (⌃⌘G/V/H, ⌃⌘U).
- Compact mode (⌃⌘S) that hides the sidebar and reveals it at the window edge.
- Link preview: ⌥-click opens a link in a card over the page; ⌘Return expands it into a tab.
- Find in page (⌘F, ⌘G, ⌘⇧G, ⌘E).
- Page dialogs (`alert`, `confirm`, `prompt`) as window sheets that name the page's origin, and file upload through the system open panel.
- Popups keep their link to the opener, so sign-in windows can report back; `window.close()` closes them. Pages can open windows only from a click. Sites that use HTTP authentication get a password sheet; passwords are kept for the session only.
- A full-page error view with Retry when a page can't load, and back/forward history menus (right-click or long-press). Video with sound waits for a click unless allowed in Settings.
- A lock or "Not Secure" in the address field, and a Connection section with the certificate in the site popover.
- Image context menu (open, save, copy address); links and text dropped on the sidebar or address field; a speaker icon on tabs playing audio.
- Tab context menu with Reload, Duplicate, Copy Link, Move to Space and Close Other Tabs; an optional Develop menu for web inspection.
- Print, Page Setup, Export as PDF and Save As (web archive).
- Open File (⌘O) for HTML files, Paste and Go, and Rain as the default browser for links and HTML files from other apps.
- Import from a Safari browsing-data export archive or a bookmarks HTML file into a chosen profile.
- Settings in one window: a sidebar of nine pages (General, Appearance, Tabs, Downloads, Passwords, Privacy, Shortcuts, Agents, Developer), Back and Forward between pages (⌘[ ⌘]), and Search Settings, which finds a setting or a menu shortcut on any page and scrolls to it. The Shortcuts page lists every menu shortcut.
- Coding agents (Claude Code, Codex) can use Rain through a local MCP server, off until turned on in Settings ▸ Agents. Each agent you add gets its own socket in Rain's container and a command to paste into `claude mcp add` or `codex mcp add`. Rain asks before an agent's first call, the agent works unseen in a session of its own, and a menu-bar item has Stop. Agents never see private windows or what password, card and one-time-code fields hold. Agents open, read, photograph and wait on pages, and click, type, press keys, choose options and answer page dialogs by real input in a window nobody sees; a tab you are looking at is read-only to them. With your leave ("its own session and my tabs", asked every time), an agent can also read your tabs, and click, type, choose and scroll in ones you aren't looking at. It does this with script events that can't open windows or prompts, and never moves, reloads or wakes your tabs. It can also add sleeping tabs or a session for you to open later. Agents can also test web apps you run on this Mac (localhost, `.localhost` and `.test` names, hosts you list) in test tabs with a throwaway store, running scripts, CSS selectors and reading the console there, instead of starting Chrome; see [docs/agent-testing.md](docs/agent-testing.md). An agent can hand a tab to you with a short note: a panel at the top right (and Pages for You in the menu-bar menu) offers Open Beside, which puts the same page, as the agent left it, next to your current tab.
- A full menu bar, labelled controls for VoiceOver, and Reduce Motion and Reduce Transparency support.

Not done yet:

- Sync between devices and Handoff are not implemented.
- Camera and microphone access for websites is not enabled.
- Password AutoFill from the system Passwords app is not available to third-party browsers on macOS; passkeys need an Apple-approved browser entitlement.

## Requirements

- macOS 15 or later to run. The toolbar uses the macOS 26 glass material when available.
- Xcode 26 or later with the macOS 26 SDK, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
- Rust with the `aarch64-apple-darwin` target, only if you rebuild the native filter engine. The built `native/AdblockFFI.xcframework` is committed.
- An Apple Development signing identity and your Team ID. The app is sandboxed with the hardened runtime, and macOS refuses to launch an unsigned test runner, so builds and tests use development signing.

The app and the native library are arm64 only. A universal build would need an Intel slice of the Rust library first.

## Build

```sh
./scripts/build_adblock_macos.sh   # optional: rebuilds native/AdblockFFI.xcframework
xcodegen generate
xcodebuild -project RainMac.xcodeproj -scheme RainMac -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData.noindex \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY='Apple Development' \
  DEVELOPMENT_TEAM=<your Team ID> build
open DerivedData.noindex/Build/Products/Debug/Rain.app
```

Replace `<your Team ID>` with the ten-character Team ID of your Apple developer account. The same value applies to a `-configuration Release` build.

### Build variants

- `RainMac` is the target to develop with. Its Debug build has the bundle ID `hehe.software.rain.mac.debug`, so it keeps its own data and appears as Rain Dev with its own icon. An installed Rain is never touched.
- `RainMacWithProvider` adds the AutoFill extension and is the App Store build. `RainMacDirect` also adds the Sparkle updater. Both need keychain groups and App IDs that belong to hehe.software, so they need your own identifiers to sign.
- A Debug build has no keychain group, so Settings ▸ Agents can't keep its switch and saved passwords are unavailable.

## Tests

Unit and flow tests run inside the app as the test host. The Debug configuration uses `RainMac/RainMacDebug.entitlements`, which adds the network-server entitlement so loopback fixture servers can bind; Release does not have it.

```sh
xcodebuild -project RainMac.xcodeproj -scheme RainMac -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData.noindex \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY='Apple Development' \
  DEVELOPMENT_TEAM=<your Team ID> -only-testing:RainMacTests \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 300 \
  -maximum-test-execution-time-allowance 600 test
python3 scripts/prepare_filter_assets.py --self-test
```

UI tests (`RainMacUITests`) need an unlocked, interactive desktop. `LaunchSmokeTests` reads the `RAIN_ACCEPTANCE_URL`, `RAIN_ACCEPTANCE_SECOND_URL`, `RAIN_ACCEPTANCE_FIRST_TITLE_CONTAINS` and `RAIN_ACCEPTANCE_SECOND_TITLE_CONTAINS` environment variables and skips without them. `AddressFieldUITests` reads `RAIN_ADDRESS_FIXTURE_URL` (any loopback page titled "Page A") and `RAIN_CARD_FIXTURE_URL` (a loopback page titled "Top idle" whose top 40 px band appends "hover", "click" and "wheel" to its title as it receives them); `RAIN_UI_SCREENSHOTS=0` skips its screenshots when the runner can't capture the screen. The runner is sandboxed and can't serve pages itself, so serve the fixtures from a shell, and pass every variable with the `TEST_RUNNER_` prefix. A skip is not a pass.

```sh
xcodebuild -project RainMac.xcodeproj -scheme RainMac -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData.noindex \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY='Apple Development' \
  DEVELOPMENT_TEAM=<your Team ID> -only-testing:RainMacUITests \
  -parallel-testing-enabled NO test
```

## Filter assets

The bundled EasyList and EasyPrivacy rules are under `RainMac/Browser/BundleLayout/Browser/Resources/`. `scripts/prepare_filter_assets.py` downloads fresh lists and converts them with the `rain-adblock-cli` binary, built with `cargo build --locked --bin rain-adblock-cli` in `native/adblock-ffi`. `scripts/build_resources.py` regenerates the scriptlet resources file. See [docs/filter-assets.md](docs/filter-assets.md).

## Layout

- `RainMac/App` — windows, sidebar, toolbar, spaces, start page, Shields popover, split view, compact mode, link preview, library windows and menus.
- `RainMac/Browser` — the WebKit runtime, filter stack, Reader, downloads, address resolution and the bundled scripts and resources (`BundleLayout/Browser`).
- `RainMac/Core` — the library database (profiles, history, bookmarks, Reading List, site shields), session snapshots, migrations and import sanitizing.
- `RainMac/Playlist` — media detection, the Playlist library and the player.
- `RainMacTests`, `RainMacUITests` — hosted unit and flow tests; the XCUITest smoke test.
- `native/` — the Rust filter engine FFI crate and its built xcframework.
- `scripts/` — the native build, filter asset preparation, resource generation and performance sampling.
- `Packages/Raindrop` — the shared Swift package for browser import and website dark mode.
- `docs/` — notes on agent testing, filter assets and the scriptlet audit.

## License

Rain for Mac is released under the Mozilla Public License 2.0; see [LICENSE](LICENSE). Third-party components and their licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). EasyList and EasyPrivacy are distributed under CC BY-SA 3.0 with attribution to The EasyList authors; the notice is in `RainMac/Browser/BundleLayout/Browser/Resources/filter-sources/LICENSE-EasyList.md`.

## Contributing

Issues and pull requests are welcome. New source files carry the MPL-2.0 header. Rain uses public Apple API only, since it is headed for the App Store too. This repository is exported from the maintainer's working repository, so an accepted pull request may arrive as part of a larger commit.

## Documentation

- [Testing local web apps with Rain](docs/agent-testing.md)
- [Filter assets](docs/filter-assets.md)
- [Scriptlet argument audit](docs/scriptlet-argument-audit.md)
- [Third-party notices](THIRD_PARTY_NOTICES.md)

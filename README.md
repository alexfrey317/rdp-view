# RDPView

Connect the iPhone to the VPN and sign in to the Windows workstation from RDPView. One connection serves Mosaic, Progress and Relay. Tap with two fingers to switch app, reload or disconnect.

Mosaic and Progress each load in their own WKWebView through the RDP virtual channel, which relays each connection to the app's own server on the workstation: Progress on port 3190 and Mosaic on port 3200. The phone runs the real pages, so nothing here needs to change when either app does. Only the selected page loads at first. Switching opens the other page over the same connection, then both stay loaded.

Mosaic only answers requests addressed to `127.0.0.1:3200`, so RDPView listens on that same port on the iPhone. The bridge still reaches port 3191 too, for an iPhone app from before it opened Mosaic, which finds Mosaic there too. Push notifications are unavailable.

## Relay

Relay follows the active tab in your regular Windows Chrome profile. WebKit on the iPhone loads each site directly, so scrolling, zooming and typing happen locally. The phone needs its own network access to the site, including VPN where required. Sign in separately on the phone. Cookies, form input, scroll position and running page state stay on each device.

Swipe across the address bar to change tabs. The phone keeps up to four recent pages in memory and can show a cached page while waiting for Windows to confirm your last swipe. Tap the tab count to see your desktop groups. Tap a group to expand it. Chrome gives Relay group membership without the desktop names or colors, so each group shows its first site and tab count. Expanding a group affects only the phone.

Opening, navigating or closing a shared tab affects the desktop and can discard unsaved work. Addresses and ordinary top-level links you follow on the phone also open in Chrome. This can make the same GET request twice. Avoid using Relay for one-time links. Scripts, form submissions and redirects on the phone aren't replayed on the desktop, so pages can diverge. Chrome URL changes are picked up on the phone. Searches use Google.

1. Run the RDPView Windows launcher as described below. An existing launcher with Relay support can stay running. Publish the background helper with `dotnet publish relay -c Release`. Copy just `Relay.exe` from `relay/bin/Release/net9.0-windows/win-x64/publish/` to a Windows machine with the .NET 9 runtime.
2. On the desktop, open `chrome://inspect/#remote-debugging` in your regular Windows Chrome. Enable remote debugging only if permitted. No extension or registry changes are needed. If the control is disabled by policy, Relay cannot connect this way.
3. Run `Relay.exe` and approve the connection in Chrome. Select a regular web tab. Relay runs in the background without a terminal. Starting it again in the same Windows session has no effect. The approved connection survives phone reconnects. After restarting Chrome or stopping Relay, run it and approve again.
4. Open `rdpview://relay` or choose Relay in the phone menu. To stop Relay, end `Relay.exe` in Task Manager. Disable remote debugging in Chrome when you no longer need it.

Chrome's approval grants broad browser access. Use this only on a trusted workstation. The helper connects to Chrome on loopback and serves one current-user pipe in the same Windows session. The RDP virtual channel carries tab titles, addresses, IDs and commands. The local-rendering client sends no viewport size or touch events and requests no images. Update both the iPhone app and the helper for this mode. Older phone builds still use the screencast protocol.

Relay uses Chrome's default browser context. It shows web tabs and new tabs, excluding incognito and settings pages. The helper skips Mosaic and Progress on loopback ports 3190, 3191 and 3200, including ordinary tabs at those addresses. Chrome reports an active tab per window. With several windows, choose a tab in the phone grid to disambiguate.

Back and Forward use this phone’s history. Sites that require insecure HTTP may be blocked by iOS. Use HTTPS where possible.

Test local rendering's bridge with `CHROMIUM=/path/to/chromium node --test relay/local.test.cjs` after `./check` with `playwright-core` installed. Run the Swift navigation checks with `bash relay/check-navigation.sh`.

For a headless integration test on Linux, run `./check` first, make `playwright-core` available to Node and run `CHROMIUM=/path/to/chromium node relay/test.cjs`. The test runs the real helper against an isolated temporary profile and local fixture. On Windows, also set `RELAY_BRIDGE` to the published `Relay.exe`. After publishing, run `node --test relay/headless.test.cjs` to check that the Windows build runs without a console. With Node 22+ and `ws` 8 installed, run `node --test relay/attachment.test.cjs` on Linux for page attachment timing. These tests use a temporary debugging endpoint and do not exercise the desktop approval prompt.

## Windows

Publish both .NET projects into the same folder.

Run `RdpViewLauncher.exe --watch` in the signed-in user's interactive session at logon. Use one scheduled instance with no time limit and ignore overlapping triggers. It waits for Windows session changes and runs the bridge in the same process only for an active RDPView client. The bridge may reach only the app ports (Progress, Mosaic and the older app port) and the Relay pipe. Windows authenticates the user.

For one-shot mode, omit `--watch` and trigger at logon and remote reconnect. The launcher exits for ordinary desktop clients. Stop the watcher before changing modes. Keep the launcher and bridge from the same build together.

The local `bridge.log` records session qualification, channel open time, retry count, first traffic and failures. Compare these timestamps with the Windows session reconnect time to isolate slow launches.

Run both executables with `--self-test`.

## iPhone

Pushes never start the macOS workflow. Run `./check` from the repository root to test Rust and both Windows programs locally. Use Bash, Rust and the .NET SDK.

When you need an installable build, commit and push to `main`, then run `./check --build-ipa`. It repeats the local checks and uses GitHub CLI to request one macOS build of `main`. The workflow reuses compiled Rust dependencies when the runner architecture, compiler and Cargo dependency files match. When GitHub has no Apple silicon runner to give (the build sits queued), start it on an Intel one: `gh workflow run ios-ipa.yml --ref main -f runner=macos-15-intel`.

The Build iOS IPA workflow produces an unsigned `RDPView.ipa` for import into LiveContainer. Use the matching Windows launcher and bridge from the same revision.

With a saved sign-in the app connects as soon as it opens. WebKit starts during sign-in. When Windows advertises Suppress Output support, RDPView requests that it pause desktop graphics. The web apps use the virtual channel and never display those graphics. The console reports milliseconds since the connection attempt began. Check time to first interaction on the phone separately.

The links `rdpview://relay`, `rdpview://mosaic` and `rdpview://progress` pick the app. Otherwise the last app opens. For one home screen icon per app, make three Shortcuts that open those links. Inside LiveContainer, wrap each link in the app's launch URL as `&open-url=` followed by the link in Base64 (`cmRwdmlldzovL3JlbGF5` for Relay, `cmRwdmlldzovL21vc2FpYw==` for Mosaic, `cmRwdmlldzovL3Byb2dyZXNz` for Progress).

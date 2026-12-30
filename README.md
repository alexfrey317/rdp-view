# RDPView

Connect the iPhone to the VPN and sign in to the Windows workstation from RDPView. One connection serves Mosaic, Progress and Relay. Tap with two fingers to switch app, reload or disconnect.

Mosaic and Progress each load in their own WKWebView through the RDP virtual channel, which relays each connection to the app's own server on the workstation: Progress on port 3190 and Mosaic on port 3200. The phone runs the real pages, so nothing here needs to change when either app does. Only the selected page loads at first. Switching opens the other page over the same connection, then both stay loaded.

Mosaic only answers requests addressed to `127.0.0.1:3200`, so RDPView listens on that same port on the iPhone. The bridge still reaches port 3191 too, for an iPhone app from before it opened Mosaic, which finds Mosaic there too. Push notifications are unavailable.

## Relay

Relay shows the active web tab in your regular Windows Chrome profile. The address bar, tab grid and controls run on the phone. Swipe across the address bar to change tabs. Opening, editing or closing a tab affects the desktop immediately, including unsaved work. The grid caches previews of tabs visited on this connection.

1. Publish and run the matching Windows launcher and bridge as described below.
2. In one Windows Chrome profile, open `chrome://extensions`, enable Developer mode if allowed, and load `relay/extension` unpacked. Copy its extension ID.
3. In Windows PowerShell run `.\relay\register.ps1 -ExtensionId <id> -Bridge 'C:\path\to\RdpViewBridge.exe'` with the published executable. This registers the native host for only that extension and Windows account. Click the Relay extension once or restart Chrome.
4. Open `rdpview://relay` or choose Relay in the connection menu. Start on a regular HTTP or HTTPS tab. Chrome shows a debugging notice while sharing. Cancel pauses sharing across phone reconnects. Click the extension in Chrome to resume during that browser session. Incognito, Chrome settings, protected pages and tabs blocked by policy are unavailable.

Chrome renders the actual tab at the phone's size. Leaving Relay detaches the debugger and restores the desktop viewport. Sites can reflow on resize. Page gestures and typing travel to Windows, so they depend on network latency. Chrome's native messages pass through a current-user named pipe, the RDP channel and a private socket pair. Relay opens no browser control port. Only enable it on a trusted workstation. The extension has broad tab and debugger permissions.

For the headless integration test on Linux, run `./check` first, make `playwright-core` available to Node and run `CHROMIUM=/path/to/chromium node relay/test.cjs`. The test creates a temporary profile, loads the unpacked extension and native host and edits a local fixture in the same live tab.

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

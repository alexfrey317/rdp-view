# RDPView

Choose Deck or Progress after connecting the iPhone to the VPN. Sign in to the Windows workstation from RDPView. Tap with two fingers for Reload, Disconnect or the Deck display mode.

- Deck uses the workstation’s local mobile site at `http://127.0.0.1:3191/`. Edge runs Deck on Windows. The default mobile view draws the visible controls and text in a nonpersistent WKWebView on the phone. RDP carries compressed layout updates and input events. The phone has no Deck HTTP listener and never loads the workstation’s scripts. Text and styles for the current screen reach the phone. Windows still handles Deck actions.
- Choose **Use image view** to switch to Edge screenshots, including for screens with unsupported controls. Switching modes or reloading starts at the task list. Save drafts first. File pickers, push notifications and opening external links are unavailable in the mobile view.
- Progress uses WKWebView and the existing RDP virtual channel to the local Progress server on port 3190.

## Windows

Publish both .NET projects into the same folder. Install Node.js 22 or newer under Program Files and Microsoft Edge. Copy the contents of `windows-bridge/mobile` except `node_modules` into a `mobile` subfolder of the publish folder. Run `npm ci --ignore-scripts` there.

Run `RdpViewLauncher.exe` in the signed-in user’s interactive session at logon and remote reconnect. It checks the active RDP session and client name before starting the bridge. The client name selects a mode. Windows authenticates the user. The launcher exits for ordinary desktop clients.

Run both executables with `--self-test`. With Deck running, `RdpViewBridge.exe --check-mobile` verifies that the installed renderer returns a Deck image. In the mobile folder, run `node --test --test-concurrency=1 deck.test.cjs surface.test.cjs`. Set `DECK_STATIC` to the Deck checkout’s `internal/web/static` directory to include the full mobile interaction test. It uses a temporary loopback server with synthetic data. Set `WEBKIT` to a Playwright WebKit executable to exercise the phone display with WebKit. The Windows side still runs Edge.

## iPhone

Pushes never start the macOS workflow. Run `./check` from the repository root to test Rust, both Windows programs and the mobile renderer locally. Use Bash, Rust, the .NET SDK, Node.js 22 or later, and Chrome (Edge on Windows). The checks expect Deck alongside this checkout. Set `DECK_STATIC` for a different location.

When you need an installable build, commit and push to `main`, then run `./check --build-ipa`. It repeats the local checks and uses GitHub CLI to request one macOS build of `main`. The workflow reuses compiled Rust dependencies when the runner architecture, compiler and Cargo dependency files match.

The Build iOS IPA workflow produces an unsigned `RDPView.ipa` for import into LiveContainer. Use the matching Windows launcher and bridge from the same revision.

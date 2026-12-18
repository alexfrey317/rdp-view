# RDPView

Choose Deck or Progress after connecting the iPhone to the VPN. Sign in to the Windows workstation from RDPView. Tap with two fingers for Reload or Disconnect.

Both apps load in a WKWebView through the RDP virtual channel, which relays each connection to the app's own server on the workstation: Progress on port 3190 and Deck's local site on port 3191. The phone runs the real pages, so nothing here needs to change when either app does.

Deck only answers requests addressed to `127.0.0.1:3191`, so RDPView listens on that same port on the iPhone. Push notifications are unavailable.

## Windows

Publish both .NET projects into the same folder.

Run `RdpViewLauncher.exe` in the signed-in user’s interactive session at logon and remote reconnect. It checks the active RDP session and client name before starting the bridge. The client name selects the one port the bridge may reach. Windows authenticates the user. The launcher exits for ordinary desktop clients.

Run both executables with `--self-test`.

## iPhone

Pushes never start the macOS workflow. Run `./check` from the repository root to test Rust and both Windows programs locally. Use Bash, Rust and the .NET SDK.

When you need an installable build, commit and push to `main`, then run `./check --build-ipa`. It repeats the local checks and uses GitHub CLI to request one macOS build of `main`. The workflow reuses compiled Rust dependencies when the runner architecture, compiler and Cargo dependency files match.

The Build iOS IPA workflow produces an unsigned `RDPView.ipa` for import into LiveContainer. Use the matching Windows launcher and bridge from the same revision.

With a saved sign-in the app connects as soon as it opens, to the app chosen last. For one home screen icon per app, give RDPView two data containers in LiveContainer, sign in once in each (Deck in one, Progress in the other), and add each container's launch URL to the home screen through Shortcuts.

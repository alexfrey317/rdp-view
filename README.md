# RDPView

Connect the iPhone to the VPN and sign in to the Windows workstation from RDPView. One connection serves both Deck and Progress. Tap with two fingers to switch app, reload or disconnect.

Each app loads in its own WKWebView through the RDP virtual channel, which relays each connection to the app's own server on the workstation: Progress on port 3190 and Deck's local site on port 3191. The phone runs the real pages, so nothing here needs to change when either app does. Both pages stay loaded, so switching between them does not reconnect.

Deck only answers requests addressed to `127.0.0.1:3191`, so RDPView listens on that same port on the iPhone. Push notifications are unavailable.

## Windows

Publish both .NET projects into the same folder.

Run `RdpViewLauncher.exe` in the signed-in user’s interactive session at logon and remote reconnect. It checks the active RDP session and client name before starting the bridge. The bridge may reach only the two app ports. Windows authenticates the user. The launcher exits for ordinary desktop clients.

The launcher also remembers whether the last connection was RDP (a desktop client or the phone) in `last-connect.txt`. An RDP client connecting gets the layout every time, and a console connection gets it only after an RDP or phone connection, so a layout made by hand is left alone. The layout needs exactly three monitors. With fewer, the launcher only brings windows that are off every monitor back onto the first one. The task needs a trigger for connecting to the console: in Task Scheduler open `RDPView iOS`, then Triggers, New, "On connection to user session", "Connection from local computer". The layout puts the open windows where they belong, full screen: Deck's terminal on the left, Chrome on the main monitor, and Outlook, Teams, OneNote, Tracker and Progress on the right with Progress on top and focused. Chrome app windows are told apart by title (`Progress`, `Tracker` or `Workspace`). It waits for the client's monitors to settle, goes over the windows twice, and writes counts only to `layout.log`. `RdpViewLauncher.exe --arrange` runs it on demand, for example from a shortcut.

Run both executables with `--self-test`.

## iPhone

Pushes never start the macOS workflow. Run `./check` from the repository root to test Rust and both Windows programs locally. Use Bash, Rust and the .NET SDK.

When you need an installable build, commit and push to `main`, then run `./check --build-ipa`. It repeats the local checks and uses GitHub CLI to request one macOS build of `main`. The workflow reuses compiled Rust dependencies when the runner architecture, compiler and Cargo dependency files match.

The Build iOS IPA workflow produces an unsigned `RDPView.ipa` for import into LiveContainer. Use the matching Windows launcher and bridge from the same revision.

With a saved sign-in the app connects as soon as it opens and shows the app used last. The links `rdpview://deck` and `rdpview://progress` pick the app. For one home screen icon per app, make two Shortcuts that open those links. Inside LiveContainer, wrap each link in the app's launch URL as `&open-url=` followed by the link in Base64 (`cmRwdmlldzovL2RlY2s=` for Deck, `cmRwdmlldzovL3Byb2dyZXNz` for Progress).

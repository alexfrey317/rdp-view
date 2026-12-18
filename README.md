# RDPView

Choose Deck or Progress after connecting the iPhone to the VPN. Sign in to the Windows workstation from RDPView. Tap with two fingers for Reload or Disconnect.

- Deck uses the workstation’s local mobile site at `http://127.0.0.1:3191/`. Headless Edge renders it at the phone’s viewport size. The RDP channel carries images and input. Deck mode opens no HTTP listener on the phone. It supports taps, scrolling and basic keyboard input. Browser features such as file pickers and notifications are unavailable.
- Progress uses WKWebView and the existing RDP virtual channel to the local Progress server on port 3190.

## Windows

Publish both .NET projects into the same folder. Install Node.js 22 or newer under Program Files and Microsoft Edge. Copy the contents of `windows-bridge/mobile` except `node_modules` into a `mobile` subfolder of the publish folder. Run `npm ci --ignore-scripts` there.

Run `RdpViewLauncher.exe` in the signed-in user’s interactive session at logon and remote reconnect. It checks the active RDP session and client name before starting the bridge. The client name selects a mode. Windows authenticates the user. The launcher exits for ordinary desktop clients.

Run both executables with `--self-test`. With Deck running, `RdpViewBridge.exe --check-mobile` verifies that the installed renderer returns a Deck image. Run `node --test deck.test.cjs` in the mobile folder for the interaction tests.

## iPhone

The Build iOS IPA workflow produces an unsigned `RDPView.ipa` for import into LiveContainer. Use the matching Windows launcher and bridge from the same revision.

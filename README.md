# RDPView

Sign in to a Windows workstation from an iPhone, either over an external VPN or using the built-in userspace AnyConnect / OpenConnect VPN client. One connection serves both Mosaic and Progress. Tap with two fingers to switch app, reload or disconnect.

When Built-in VPN is enabled in RDPView, the app seals the optional VPN password and authenticator TOTP secret on-device with Face ID and the Secure Enclave, signs in to the configured gateway over HTTPS + SAML SSO inside an ephemeral WKWebView, establishes a pure-Rust CSTP tunnel with a userspace `smoltcp` IPv4 stack and in-tunnel DNS resolver, and tunnels RDP directly inside the app without requiring `NEPacketTunnelProvider` or a paid Apple Developer account.

With saved credentials, RDPView starts loading the sign-in page during Face ID and waits for approval before filling the account. For the first 25 minutes after automatic sign-in, RDPView can reconnect without another prompt. For up to eight hours from that sign-in, Face ID lets it try the same account and gateway again. If the gateway rejects the session, sign-in continues with that approval. Reconnecting never resets the clock. Manual sign-ins last only for the current connection.

Choose “Disconnect & Sign Out VPN” to clear the local session and request gateway logout. In Settings, “Clear Cached VPN Session” also works after the reuse window ends. RDPView shows a warning if it cannot confirm that the gateway rejects the old session.

Each app loads in its own WKWebView through the RDP virtual channel, which relays each connection to the app's own server on the workstation: Progress on port 3190 and Mosaic on port 3200. The phone runs the real pages, so nothing here needs to change when either app does. Only the selected page loads at first. Switching opens the other page over the same connection, then both stay loaded.

Mosaic only answers requests addressed to `127.0.0.1:3200`, so RDPView listens on that same port on the iPhone. The bridge still reaches port 3191 too, for an iPhone app from before it opened Mosaic, which finds Mosaic there too. Push notifications are unavailable.

## Windows

Publish both .NET projects into the same folder.

Run `RdpViewLauncher.exe --watch` in the signed-in user's interactive session at logon. Use one scheduled instance with no time limit and ignore overlapping triggers. It waits for Windows session changes and runs the bridge in the same process only for an active RDPView client. The bridge may reach only the app ports (Progress, Mosaic, and the port an older app build asks on). Windows authenticates the user.

For one-shot mode, omit `--watch` and trigger at logon and remote reconnect. The launcher exits for ordinary desktop clients. Stop the watcher before changing modes. Keep the launcher and bridge from the same build together.

The local `bridge.log` records session qualification, channel open time, retry count, first traffic and failures. Compare these timestamps with the Windows session reconnect time to isolate slow launches.

Run both executables with `--self-test`.

### Mosaic dictation on iPhone

Tap the microphone in Mosaic and allow dictation, speech recognition and
microphone access. The square appears after the first audio buffer arrives.
Tap it to stop and review the draft. RDPView uses Apple Speech on the phone
when available. Apple may process audio for other languages. Only text goes
to the workstation. Switching workspaces or leaving the app stops capture.

## iPhone

Pushes never start the macOS workflow. Run `./check` from the repository root to test Rust and both Windows programs locally. Use Bash, Rust and the .NET SDK.

When you need an installable build, commit and push to `main`, then run `./check --build-ipa`. It repeats the local checks and uses GitHub CLI to request one macOS build of `main`. The workflow reuses compiled Rust dependencies when the runner architecture, compiler and Cargo dependency files match. When GitHub has no Apple silicon runner to give (the build sits queued), start it on an Intel one: `gh workflow run ios-ipa.yml --ref main -f runner=macos-15-intel`.

The Build iOS IPA workflow produces an unsigned `RDPView.ipa` for import into LiveContainer. Use the matching Windows launcher and bridge from the same revision.

With a saved sign-in the app connects as soon as it opens. When Windows advertises Suppress Output support, RDPView requests that it pause desktop graphics. The web apps use the virtual channel and never display those graphics. The console reports milliseconds from the start of the connection to each VPN sign-in step and workspace startup. Check time to first interaction on the phone separately.

On macOS, run `bash test-vpn-signin.sh` to check page loading, cancellation, session reuse and fallback with a simulated gateway and biometric prompt.

The links `rdpview://mosaic` and `rdpview://progress` pick the app. Otherwise the last app opens. For one home screen icon per app, make two Shortcuts that open those links. Inside LiveContainer, wrap each link in the app's launch URL as `&open-url=` followed by the link in Base64 (`cmRwdmlldzovL21vc2FpYw==` for Mosaic, `cmRwdmlldzovL3Byb2dyZXNz` for Progress).

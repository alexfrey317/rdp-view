# RDPView

An iOS app and Windows Dynamic Virtual Channel (`WTSVirtualChannelOpenEx`) bridge that opens local web apps (such as Progress on `:3190`) inside a native `WKWebView` over a standard RDP (TCP 3389) Dynamic Virtual Channel (`rdpview`).

## Components

- `windows-bridge/` — C# .NET 9 user-mode bridge that attaches to the `rdpview` Dynamic Virtual Channel inside an active RDP session and forwards framed streams to allowlisted `127.0.0.1` ports (`3190`, `35826` by default).
- `ios-core/` — Rust static library built on `ironrdp` (`ironrdp-connector`, `ironrdp-dvc`, `ironrdp-session`, `ironrdp-tokio`) that authenticates via NLA/TLS over TCP 3389, binds a local loopback port on iOS, and multiplexes `WKWebView` TCP streams over the `rdpview` DVC.
- `ios-app/` — SwiftUI + `WKWebView` iOS app (XcodeGen project).
- `.github/workflows/ios-ipa.yml` — Builds an unsigned `RDPView.ipa` on GitHub Actions `macos-latest` for sideloading with LiveContainer.

## Running the Windows bridge

```bat
cd windows-bridge
dotnet build -c Release
dotnet bin\Release\net9.0-windows\RdpViewBridge.dll --ports=3190,35826
```

## Getting the iOS `.ipa`

Push this repository to GitHub (`main`), open the **Actions -> Build iOS IPA** workflow run, download the `RDPView-ipa` artifact, and import `RDPView.ipa` into LiveContainer on iOS.

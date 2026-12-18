import SwiftUI
import WebKit

struct DeckWebView: View {
    let showOptions: () -> Void
    let disconnect: () -> Void
    let useImages: () -> Void
    @State private var ready = false
    @State private var failed = false
    @State private var retry = UUID()

    var body: some View {
        ZStack {
            if !failed {
                DeckPage(showOptions: showOptions) { success in
                    guard !failed else { return }
                    ready = success
                    failed = !success
                }
                .id(retry)
                .opacity(ready ? 1 : 0)
            }
            if !ready {
                VStack(spacing: 16) {
                    if failed {
                        Text("Deck couldn’t load the mobile view.")
                        Button("Try again") {
                            retry = UUID()
                            failed = false
                        }
                        Button("Use image view", action: useImages)
                    } else {
                        ProgressView("Opening Deck…")
                    }
                    Button("Disconnect", action: disconnect)
                }
            }
        }
        .task(id: retry) {
            try? await Task.sleep(nanoseconds: 18_000_000_000)
            if !Task.isCancelled && !ready { failed = true }
        }
    }
}

private struct DeckPage: UIViewRepresentable {
    let showOptions: () -> Void
    let completion: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(showOptions: showOptions, completion: completion)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "display")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.scrollView.delaysContentTouches = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.options))
        tap.numberOfTouchesRequired = 2
        web.addGestureRecognizer(tap)
        if let file = Bundle.main.url(forResource: "DeckDisplay", withExtension: "html"),
           let html = try? String(contentsOf: file, encoding: .utf8) {
            web.loadHTMLString(html, baseURL: nil)
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.poll?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "display", contentWorld: .page)
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        let showOptions: () -> Void
        let completion: (Bool) -> Void
        var poll: Task<Void, Never>?
        private var buffer = [UInt8](repeating: 0, count: 2_097_152)

        init(showOptions: @escaping () -> Void, completion: @escaping (Bool) -> Void) {
            self.showOptions = showOptions
            self.completion = completion
        }

        @objc func options() { showOptions() }

        private func fail() {
            poll?.cancel()
            completion(false)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard message.frameInfo.isMainFrame, var request = message.body as? [String: Any] else {
                replyHandler(nil, "Invalid request")
                return
            }
            if request["error"] != nil {
                fail()
                replyHandler("", nil)
                return
            }
            // A reload can leave one response in the shared RDP receive slot.
            var uuid = UUID().uuid
            let token = withUnsafeBytes(of: &uuid) { Array($0) }
            request["token"] = token.map { String(format: "%02x", $0) }.joined()
            request["type"] = "surface"
            guard poll == nil, DeckMobile.send(request) else {
                replyHandler(nil, "Couldn’t send the display request")
                return
            }
            poll = Task {
                defer { poll = nil }
                let limit = ContinuousClock.now + .seconds(12)
                while !Task.isCancelled && ContinuousClock.now < limit {
                    let count = buffer.withUnsafeMutableBufferPointer { rdpview_deck_frame($0.baseAddress, $0.count) }
                    if count >= 17 && buffer[1..<17].elementsEqual(token) {
                        if buffer[0] == 6 {
                            replyHandler(String(decoding: buffer[17..<count], as: UTF8.self), nil)
                            completion(true)
                            return
                        }
                        if buffer[0] == 7 { break }
                    }
                    try? await Task.sleep(nanoseconds: 12_000_000)
                }
                replyHandler(nil, "Display unavailable")
            }
        }
    }
}

import SwiftUI
import WebKit

// This web view only runs the bundled renderer. Site data is passed as a
// structured argument and the page's scripts never run in the phone process.
struct DesktopView: UIViewRepresentable {
    let browser: RelayBrowser
    let item: RelayMessage

    func makeCoordinator() -> Coordinator { Coordinator(browser) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "relay")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isUserInteractionEnabled = false
        view.navigationDelegate = context.coordinator
        view.scrollView.delaysContentTouches = false
        if let url = Bundle.main.url(forResource: "RelayPage", withExtension: "html"),
           let html = try? String(contentsOf: url, encoding: .utf8) {
            view.loadHTMLString(html, baseURL: nil)
        } else {
            context.coordinator.failed()
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.update(item, in: view)
        if item.id != browser.selected { view.endEditing(true) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        weak var browser: RelayBrowser?
        private var latest: RelayMessage?
        private var rendered: String?
        private var ready = false
        init(_ browser: RelayBrowser) { self.browser = browser }

        func update(_ item: RelayMessage, in view: WKWebView) {
            guard item.document != latest?.document || item.content != latest?.content else { return }
            latest = item
            if ready { render(view) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            render(webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed() }

        func failed() {
            Task { @MainActor in
                guard let browser, browser.document?.id == latest?.id else { return }
                browser.failure = "Couldn’t display this page. Try browsing on this iPhone."
            }
        }

        private func render(_ view: WKWebView) {
            guard let key = latest?.document, let payload = latest?.content else { return }
            let arguments = ["key": key, "payload": payload, "loader": latest?.loader ?? key]
            // Keep local scrolling active for updates to the same page.
            if rendered != key { view.isUserInteractionEnabled = false }
            view.callAsyncJavaScript("render(key, payload, loader)", arguments: arguments,
                                     in: nil, in: .page) { [weak self, weak view] result in
                guard let self, self.latest?.document == key else { return }
                if case .failure = result { self.failed() }
                else {
                    self.rendered = key
                    view?.isUserInteractionEnabled = true
                }
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                  let key = body["document"] as? String, let action = body["action"] as? [String: Any] else { return }
            browser?.act(document: key, action: action)
        }
    }
}

import SwiftUI
import WebKit
import Combine

@MainActor
final class RelayBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var tabs = [ChromeTab]()
    @Published var selected: Int?
    @Published var created: Int?
    @Published var openingTab = false
    @Published var notice: String?
    @Published var failure: String?
    @Published var url: URL?
    @Published var progress = 0.0
    @Published private(set) var web: WKWebView?
    @Published private(set) var desktop = false
    @Published private(set) var documents = [RelayMessage]()
    private var preferDesktop = true
    var document: RelayMessage? { documents.first { $0.id == selected && $0.url == current?.url } }
    var readyForInput: Bool { !switching && document?.selection == selection }
    var current: ChromeTab? { tabs.first { $0.id == selected } }
    private var connection: RelayConnection?
    private var observations = Set<AnyCancellable>()
    @Published private var requestedTab: Int?
    private var selection = 0
    var switching: Bool { requestedTab != nil || openingTab }
    var recoveryAction: String { pages.first?.submissionHost == nil ? "Try again" : "Return to page" }
    private var revision = 0
    private var deadline: Task<Void, Never>?

    // Chrome's numeric IDs restart on reconnect. Cache by the actual tab
    // target so a reconnect cannot show another tab's history or form.
    @MainActor private final class Page {
        let key: String
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        var navigation = RelayNavigation()
        var preview: UIImage?
        var failure: String?
        var retryURL: URL?
        var submissionHost: String?
        var direction = 0
        init(_ key: String) { self.key = key }
    }
    private var pages = [Page]()

    func connect() {
        disconnect()
        notice = nil
        guard let link = RelayConnection(descriptor: rdpview_relay_open()) else {
            notice = "Waiting for the workstation."
            return
        }
        connection = link
        link.send(["type": "local", "desktop": preferDesktop])
        deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.connection === link else { return }
            self.disconnect()
            self.notice = "No tab list received. Check that the latest Relay helper is running on Windows."
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            while let message = try? link.receive() {
                await self?.receive(message, from: link)
            }
            await self?.ended(link)
        }
    }

    func disconnect() {
        deadline?.cancel()
        deadline = nil
        connection?.stop()
        connection = nil
        documents = []
        display(nil)
        for page in pages { page.navigation.disconnected() }
        revision = 0
        selection = 0
        requestedTab = nil
        tabs = []
        selected = nil
        created = nil
        openingTab = false
    }

    private func ended(_ link: RelayConnection) {
        guard connection === link else { return }
        disconnect()
        notice = "Open Chrome on Windows and check that Relay is running."
    }

    func changeRenderer() {
        preferDesktop = !desktop
        connect()
    }

    func act(document key: String, action: [String: Any]) {
        guard desktop, readyForInput, document?.document == key, let selected else { return }
        connection?.send(["type": "action", "id": selected, "document": key, "action": action])
    }

    func send(_ type: String, id: Int? = nil) {
        guard let connection else { return }
        var message: [String: Any] = ["type": type]
        if type == "select" {
            guard let id, id != (requestedTab ?? selected), let tab = tabs.first(where: { $0.id == id }) else { return }
            selection += 1
            message["selection"] = selection
            requestedTab = id
            // Show a warm page immediately. Keep input locked until Windows
            // confirms the final swipe, including a reversal to the same tab.
            if desktop, documents.contains(where: { $0.id == id && $0.url == tab.url }) {
                selected = id
                url = URL(string: tab.url)
                failure = nil
            } else if !desktop, let page = pages.first(where: { $0.key == tab.key }),
               page.navigation.desktop?.absoluteString == tab.url {
                selected = id
                activate(tab)
            }
        }
        if type == "new" {
            guard !openingTab else { return }
            openingTab = true
        }
        message["id"] = id ?? selected
        connection.send(message)
    }

    func swipe(by offset: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == (requestedTab ?? selected) }) else { return }
        let next = index + offset
        if tabs.indices.contains(next) { send("select", id: tabs[next].id) }
    }

    private func receive(_ message: RelayMessage, from link: RelayConnection) {
        guard connection === link else { return }
        deadline?.cancel()
        switch message.type {
        case "tabs":
            if let acknowledged = message.selection {
                guard acknowledged >= selection else { return }
            } else if let requestedTab, message.id != requestedTab,
                      message.tabs?.contains(where: { $0.id == requestedTab }) == true {
                // Older helpers only acknowledge by tab ID.
                return
            }
            requestedTab = nil
            desktop = message.desktop == true
            // An older poll may still contain tab closures or a reorder.
            // Ignore only the selected page's stale navigation.
            let previous = current
            let stale = message.id == selected && (message.revision ?? 0) < revision
            tabs = (message.tabs ?? []).map { tab in
                if stale, let previous, previous.key == tab.key { return previous }
                return tab
            }
            selected = message.id
            notice = nil
            documents.removeAll { item in !tabs.contains { $0.id == item.id && $0.url == item.url } }
            pages.removeAll { page in !tabs.contains { $0.key == page.key } }
            guard let tab = current else {
                display(nil)
                notice = "Choose a web tab or tap + to open one."
                return
            }
            if desktop {
                failure = nil
                url = tab.url.isEmpty ? nil : URL(string: tab.url)
                if let url, !RelayNavigation.shareable(url) {
                    self.url = nil
                    failure = "Private address. Continue on Windows."
                }
                return
            }
            if tab.key == previous?.key && tab.url == previous?.url { return }
            if tab.url.isEmpty {
                pages.removeAll { $0.key == tab.key }
                display(nil)
                return
            }
            guard let destination = URL(string: tab.url), RelayNavigation.shareable(destination) else {
                display(nil)
                failure = "This address can’t be shared. Open the site directly on this phone."
                return
            }
            let page = activate(tab)
            let changed = page.navigation.received(destination)
            if changed && page.view.url == destination {
                page.failure = nil
                page.retryURL = nil
                failure = nil
            } else if changed || (page.failure == nil && !page.view.isLoading && page.view.url == nil) {
                load(destination)
            }
        case "content":
            guard desktop, message.selection == selection, message.id == selected,
                  message.url == current?.url, message.document != nil, let content = message.content else { return }
            guard !content.isEmpty else {
                failure = "Chrome couldn’t read this page. Try browsing on this iPhone."
                return
            }
            failure = nil
            documents.removeAll { $0.id == selected }
            documents.insert(message, at: 0)
            if documents.count > 4 { documents.removeLast() }
        case "rejected":
            if desktop, message.selection == selection, message.id == selected {
                failure = "This control changed on Windows. Refresh the view and try again."
            }
        case "created":
            openingTab = false
            if message.id == selected { created = message.id }
        case "error":
            if let acknowledged = message.selection, acknowledged < selection { return }
            requestedTab = nil
            openingTab = false
            notice = message.message
        default: break
        }
    }

    @discardableResult private func activate(_ tab: ChromeTab) -> Page {
        let page: Page
        if let index = pages.firstIndex(where: { $0.key == tab.key }) {
            page = pages.remove(at: index)
        } else {
            page = Page(tab.key)
            page.view.navigationDelegate = self
            page.view.allowsBackForwardNavigationGestures = true
            page.view.scrollView.delaysContentTouches = false
        }
        pages.insert(page, at: 0)
        if pages.count > 4 { pages.removeLast() }
        display(page.view)
        return page
    }

    private func display(_ view: WKWebView?) {
        if view != nil && web === view { return }
        observations.removeAll()
        web = view
        url = nil
        failure = view == nil ? nil : pages.first?.failure
        progress = 0
        guard let view else { return }
        view.publisher(for: \.url).sink { [weak self] in self?.url = $0 }.store(in: &observations)
        view.publisher(for: \.estimatedProgress).sink { [weak self] in self?.progress = $0 }.store(in: &observations)
    }

    func snapshot() {
        guard let web, let page = pages.first, page.view === web else { return }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 240
        web.takeSnapshot(with: config) { [weak self, weak page] image, _ in
            page?.preview = image
            self?.objectWillChange.send()
        }
    }

    func preview(_ tab: ChromeTab) -> UIImage? {
        pages.first { $0.key == tab.key }?.preview
    }

    func go(_ text: String) {
        guard !switching, let tab = current else { return }
        guard let destination = RelayNavigation.address(text), !RelayNavigation.workspaceApp(destination) else {
            failure = "Enter a web address or search term."
            return
        }
        if desktop {
            connection?.send(["type": "navigate", "id": tab.id, "url": destination.absoluteString])
            return
        }
        activate(tab)
        sync(destination)
        load(destination)
    }

    private func load(_ destination: URL) {
        failure = nil
        pages.first?.failure = nil
        pages.first?.submissionHost = nil
        pages.first?.retryURL = destination
        web?.load(URLRequest(url: destination))
    }

    func reload() {
        if desktop && !switching { send("reload"); return }
        guard !switching, web != nil else { return }
        if failure != nil, let page = pages.first {
            if let retryURL = page.retryURL { load(retryURL) }
            else {
                // Return to the form without submitting it a second time.
                page.failure = nil
                failure = nil
            }
        } else { web?.reload() }
    }

    func history(back: Bool) {
        if desktop && !switching { send(back ? "back" : "forward"); return }
        guard !switching, let web else { return }
        if back, failure != nil, let restored = web.url {
            pages.first?.failure = nil
            pages.first?.retryURL = nil
            failure = nil
            pages.first?.direction = -1
            sync(restored, history: true)
            pages.first?.direction = 0
        } else if back {
            pages.first?.direction = -1
            web.goBack()
        } else {
            pages.first?.direction = 1
            web.goForward()
        }
    }

    private func sync(_ destination: URL, history: Bool = false) {
        guard let tab = current, let page = pages.first, page.key == tab.key,
              page.navigation.send(destination, history: history) else { return }
        revision += 1
        connection?.send(["type": "navigate", "id": tab.id, "url": destination.absoluteString,
                          "revision": revision, "history": history, "direction": page.direction])
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Forms, scripts, redirects and subframes stay in WebKit.
        if webView === web, action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame != false,
           action.request.httpMethod == "GET", let destination = action.request.url,
           action.navigationType == .linkActivated || action.navigationType == .backForward {
            guard !switching else {
                decisionHandler(.cancel)
                return
            }
            sync(destination, history: action.navigationType == .backForward)
            pages.first?.direction = 0
            if action.targetFrame == nil {
                decisionHandler(.cancel)
                webView.load(action.request)
                return
            }
        }
        if action.targetFrame?.isMainFrame == true, let page = pages.first(where: { $0.view === webView }) {
            let get = action.request.httpMethod == "GET"
            page.retryURL = get ? action.request.url : nil
            page.submissionHost = get ? nil : action.request.url?.host ?? "this site"
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pages.first { $0.view === webView }?.failure = nil
        if webView === web { failure = nil }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let error = error as NSError
        guard let page = pages.first(where: { $0.view === webView }), error.code != NSURLErrorCancelled,
              !(error.domain == "WebKitErrorDomain" && error.code == 102) else { return }
        // A provisional failure can leave webView.url pointing at the previous page.
        let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        if page.submissionHost == nil { page.retryURL = failed ?? page.retryURL ?? webView.url }
        let host = failed?.host ?? page.submissionHost ?? page.retryURL?.host ?? "this site"
        page.failure = Self.loadError(error, host: host)
        if webView === web { failure = page.failure }
    }

    private static func loadError(_ error: NSError, host: String) -> String {
        // A localized error can include the full URL, including sign-in parameters.
        let reason: String
        switch error.domain == NSURLErrorDomain ? error.code : 0 {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            reason = "This iPhone couldn’t find \(host). Check the address or VPN."
        case NSURLErrorCannotConnectToHost:
            reason = "This iPhone couldn’t connect to \(host)."
        case NSURLErrorTimedOut:
            reason = "The connection to \(host) timed out."
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
            reason = "Check your iPhone’s connection and try \(host) again."
        case NSURLErrorAppTransportSecurityRequiresSecureConnection:
            reason = "This iPhone requires a secure connection to \(host). Try HTTPS."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            reason = "This iPhone couldn’t verify the secure connection to \(host)."
        default:
            reason = "This iPhone couldn’t load \(host)."
        }
        return "\(reason)\n\(error.domain) \(error.code)"
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === web { webView.reload() }
    }
}

struct RelayCanvas: UIViewRepresentable {
    let web: WKWebView
    let options: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(options) }

    func makeUIView(context: Context) -> WKWebView {
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.showOptions))
        tap.numberOfTouchesRequired = 2
        tap.delaysTouchesEnded = false
        context.coordinator.tap = tap
        web.addGestureRecognizer(tap)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        if let tap = coordinator.tap { web.removeGestureRecognizer(tap) }
    }

    final class Coordinator: NSObject {
        let options: () -> Void
        weak var tap: UITapGestureRecognizer?
        init(_ options: @escaping () -> Void) { self.options = options }
        @objc func showOptions() { options() }
    }
}

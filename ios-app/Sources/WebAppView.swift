import SwiftUI
import WebKit

struct WebAppView: View {
    let url: URL
    let name: String
    let connected: Bool
    let shown: Bool
    @Environment(\.scenePhase) private var phase
    let showOptions: () -> Void
    let disconnect: () -> Void
    let makeWebView: @MainActor () -> WKWebView
    let loaded: () -> Void
    @State private var loading = true
    @State private var failed = false
    @State private var attempt = 0
    @State private var opened = false

    var body: some View {
        ZStack {
            WebPage(url: url, connected: connected, visible: shown && !failed && phase != .background,
                    showOptions: showOptions, makeWebView: makeWebView) { success in
                loading = false
                failed = !success
                if success {
                    opened = true
                    loaded()
                }
            }
            .id(attempt)
            .opacity(loading || failed ? 0 : 1)

            if loading {
                VStack(spacing: 16) {
                    ProgressView("Opening \(name)…")
                    Button("Connection options", action: showOptions)
                    Button("Disconnect", action: disconnect)
                }
            } else if failed {
                VStack(spacing: 16) {
                    Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                    Text("\(name) didn’t finish loading.").font(.headline)
                    Button("Try again") {
                        loading = true
                        failed = false
                        attempt += 1
                    }.buttonStyle(.borderedProminent)
                    Button("Connection options", action: showOptions)
                    Button("Disconnect", action: disconnect)
                }
            }
        }
        .onChange(of: connected) { online in
            // Only retry the initial GET. A loaded page owns its own reconnect
            // logic and may have unsent edits or an ambiguous submission.
            if online && !opened {
                loading = true
                failed = false
                attempt += 1
            }
        }
        .task(id: attempt) {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !Task.isCancelled && loading {
                loading = false
                failed = true
            }
        }
    }
}

private struct WebPage: UIViewRepresentable {
    let url: URL
    let connected: Bool
    let visible: Bool
    let showOptions: () -> Void
    let makeWebView: @MainActor () -> WKWebView
    let completion: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(showOptions: showOptions, completion: completion) }

    func makeUIView(context: Context) -> WKWebView {
        let web = makeWebView()
        if url.absoluteString == "http://127.0.0.1:3200/" {
            web.configuration.userContentController.addScriptMessageHandler(
                context.coordinator.dictation, contentWorld: .page, name: "mosaicDictation")
        }
        web.navigationDelegate = context.coordinator
        web.scrollView.delaysContentTouches = false
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.options))
        tap.numberOfTouchesRequired = 2
        tap.delaysTouchesEnded = false
        web.addGestureRecognizer(tap)
        web.allowsBackForwardNavigationGestures = true
        web.load(URLRequest(url: url, timeoutInterval: 18))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.dictation.enabled = visible && connected
        #if os(iOS)
        if !connected { web.endEditing(true) }
        #endif
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.dictation.enabled = false
        web.configuration.userContentController.removeScriptMessageHandler(forName: "mosaicDictation", contentWorld: .page)
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let dictation = MosaicDictation()
        let completion: (Bool) -> Void

        let showOptions: () -> Void

        @objc func options() { showOptions() }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            dictation.reset()
            completion(false)
        }

        func webView(_ web: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            dictation.reset()
        }

        init(showOptions: @escaping () -> Void, completion: @escaping (Bool) -> Void) {
            self.showOptions = showOptions
            self.completion = completion
        }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            web.callAsyncJavaScript("""
                  if (!document.querySelector('#board-view')) return true;
                  if (!document.querySelector('link[href="/app.css"]')?.sheet) return false;
                  const week = document.querySelector('#week-label');
                  if (!week || week.textContent.trim()) return true;
                  return await new Promise(resolve => {
                    const observer = new MutationObserver(() => {
                      if (week.textContent.trim()) finish(true);
                    });
                    const timeout = setTimeout(() => finish(false), 12000);
                    function finish(ready) {
                      observer.disconnect();
                      clearTimeout(timeout);
                      resolve(ready);
                    }
                    observer.observe(week, {childList:true, characterData:true, subtree:true});
                  });
                """, arguments: [:], in: nil, in: .page) { [weak self] result in
                    switch result {
                    case .success(let value): self?.completion(value as? Bool == true)
                    case .failure: self?.completion(false)
                    }
                }
        }

        func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { completion(false) }
        }

        func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { completion(false) }
        }
    }
}

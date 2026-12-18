import SwiftUI
import WebKit

struct WebAppView: View {
    let url: URL
    let app: TargetApp
    @State private var loading = true
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        ZStack {
            WebPage(url: url, app: app) { success in
                loading = false
                failed = !success
            }
            .id(attempt)
            .opacity(loading || failed ? 0 : 1)

            if loading {
                ProgressView("Opening \(app.rawValue)…")
            } else if failed {
                VStack(spacing: 16) {
                    Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                    Text("\(app.rawValue) didn’t finish loading.").font(.headline)
                    Button("Try again") {
                        loading = true
                        failed = false
                        attempt += 1
                    }.buttonStyle(.borderedProminent)
                }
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
    let app: TargetApp
    let completion: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(app: app, completion: completion) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.load(URLRequest(url: url, timeoutInterval: 18))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.navigationDelegate = nil
        web.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let app: TargetApp
        let completion: (Bool) -> Void

        init(app: TargetApp, completion: @escaping (Bool) -> Void) {
            self.app = app
            self.completion = completion
        }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            guard app == .progress else { completion(true); return }
            web.callAsyncJavaScript("""
                  if (!document.querySelector('#board-view')) return true;
                  if (!document.querySelector('link[href="/app.css"]')?.sheet) return false;
                  const style = document.createElement('style');
                  style.textContent = `@media (max-width: 640px) {
                    header .logo { display: none }
                    header .week { order: 2; flex: 0 0 100%; justify-content: space-between }
                    header .week button { min-height: 36px; white-space: nowrap }
                    header .tabs button { min-height: 32px; padding-inline: 10px }
                  }`;
                  document.head.append(style);
                  const week = document.querySelector('#week-label');
                  if (!week) return true;
                  for (let i = 0; i < 60 && !week.textContent.trim(); i++) {
                    await new Promise(resolve => setTimeout(resolve, 200));
                  }
                  return !!week.textContent.trim();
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

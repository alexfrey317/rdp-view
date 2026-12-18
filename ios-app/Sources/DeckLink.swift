import SwiftUI

struct DeckLink: View {
    @AppStorage("deck_web_address") private var saved = ""
    @State private var address = ""
    @Environment(\.dismiss) private var dismiss

    private var url: URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text),
              parts.scheme == "https", parts.host?.hasSuffix(".ts.net") == true,
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.query == nil, parts.fragment == nil else { return nil }
        return parts.url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://deck.example.ts.net", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Deck phone app")
                } footer: {
                    Text("Use the address from deck web status. This opens HTTPS outside RDP in your browser. Use a browser already paired with Deck.")
                }
                if let url {
                    Link(destination: url) {
                        Label("Open Deck in browser", systemImage: "arrow.up.right.square")
                    }
                } else if !address.isEmpty {
                    Text("Enter the HTTPS address ending in .ts.net without a path or query.")
                }
            }
            .onAppear { address = saved }
            .onChange(of: address) { _ in saved = url?.absoluteString ?? "" }
            .navigationTitle("Deck")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

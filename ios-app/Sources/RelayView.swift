import SwiftUI

struct RelayView: View {
    let active: Bool
    let options: () -> Void
    @StateObject private var browser = RelayBrowser()
    @State private var address = ""
    @State private var overview = false
    @State private var editingTab: Int?
    private var editing: Bool { editingTab != nil && editingTab == browser.selected }
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RelayCanvas(browser: browser, options: options)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(!browser.waiting && browser.notice == nil)
                    .clipped()
                if let notice = browser.notice {
                    VStack(spacing: 16) {
                        Image(systemName: "globe").font(.system(size: 48)).foregroundStyle(.blue)
                        Text(notice).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Reconnect", action: browser.connect).buttonStyle(.bordered)
                    }.padding(32)
                } else if browser.current?.url.isEmpty == true {
                    VStack(spacing: 16) {
                        Image(systemName: "globe").font(.system(size: 52)).foregroundStyle(.blue)
                        Text(browser.current?.title ?? "New Tab").font(.title2.bold())
                        Text("Search or enter an address below.").foregroundStyle(.secondary)
                    }
                } else if browser.waiting {
                    ProgressView("Opening Chrome…")
                }
                if editing {
                    Color.black.opacity(0.2).onTapGesture { editingTab = nil }
                }
            }
            if browser.current?.loading == true { ProgressView().progressViewStyle(.linear) }
            VStack(spacing: 4) {
                addressBar.disabled(browser.openingTab)
                if !editing { toolbar.disabled(browser.openingTab) }
            }
            .padding(.horizontal, 14).padding(.top, 7)
            .background(.bar)
        }
        .tint(.blue)
        .sheet(isPresented: $overview) { tabGrid }
        .onAppear { if active { browser.connect() } }
        .onChange(of: active) { if $0 { browser.connect() } else { browser.disconnect() } }
        .onChange(of: browser.selected) { id in
            if editingTab != id { editingTab = nil }
        }
        .onChange(of: browser.created) { id in
            if id != nil && id == browser.selected {
                address = ""
                editingTab = id
            }
        }
        .onDisappear { browser.disconnect() }
    }

    private var addressBar: some View {
        HStack {
            HStack(spacing: 10) {
                if let destination = editingTab, destination == browser.selected {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search or enter address", text: $address)
                        .keyboardType(.webSearch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($addressFocused)
                        .onAppear { addressFocused = true }
                        .onChange(of: addressFocused) { if !$0 { editingTab = nil } }
                        .submitLabel(.go)
                        .onSubmit {
                            if destination == browser.selected && !address.isEmpty {
                                browser.send("go", id: destination, text: address)
                            }
                            editingTab = nil
                        }
                    Button { address = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Clear address")
                } else {
                    Button {
                        address = browser.current?.url ?? ""
                        editingTab = browser.selected
                    } label: {
                        HStack {
                            Image(systemName: browser.current?.url.hasPrefix("http:") == true ? "exclamationmark.triangle" : "globe")
                            Text(browser.current?.host ?? "Search or enter address")
                                .lineLimit(1).frame(maxWidth: .infinity)
                        }.contentShape(Rectangle())
                    }
                    control("Reload", "arrow.clockwise") { browser.send("reload") }
                }
            }
            .padding(.leading, 14).padding(.trailing, editing ? 14 : 0)
            .frame(height: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            .foregroundStyle(.primary)
            .simultaneousGesture(DragGesture(minimumDistance: 48).onEnded { swipe in
                guard !editing, let i = browser.tabs.firstIndex(where: { $0.id == browser.selected }) else { return }
                let next = i + (swipe.translation.width < 0 ? 1 : -1)
                if browser.tabs.indices.contains(next) { browser.send("select", id: browser.tabs[next].id) }
            })
            if editing { Button("Cancel") { editingTab = nil } }
        }
    }

    private var toolbar: some View {
        HStack {
            control("Back", "chevron.left") { browser.send("back") }
            Spacer()
            if browser.typing {
                control("Hide keyboard", "keyboard.chevron.compact.down") {
                    browser.screen?.resignFirstResponder()
                }
            } else {
                control("Forward", "chevron.right") { browser.send("forward") }
            }
            Spacer()
            control("New tab", "plus", action: newTab)
                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            Spacer()
            Button { overview = true } label: {
                Text("\(browser.tabs.count)").font(.caption.bold())
                    .frame(width: 24, height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(lineWidth: 2))
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("\(browser.tabs.count) tabs")
            Spacer()
            Menu {
                Button(action: newTab) { Label("New tab", systemImage: "plus") }
                if let current = browser.current {
                    if let url = URL(string: current.url), !current.url.isEmpty {
                        ShareLink(item: url)
                    }
                    Button(role: .destructive) { browser.send("close", id: current.id) } label: {
                        Label("Close tab", systemImage: "xmark")
                    }
                }
                Button(action: options) { Label("Connection options", systemImage: "desktopcomputer") }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }.accessibilityLabel("More")
        }
        .font(.title3.weight(.medium)).buttonStyle(.plain)
        .padding(.bottom, 4)
    }

    private func control(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 44, height: 44) }
            .accessibilityLabel(title)
    }

    private func newTab() {
        overview = false
        browser.send("new")
    }

    private var tabGrid: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 14)], spacing: 16) {
                    ForEach(browser.tabs) { tab in
                        VStack(spacing: 0) {
                            HStack {
                                Text(tab.title.isEmpty ? tab.host : tab.title)
                                    .font(.subheadline.weight(.medium)).lineLimit(1)
                                Spacer(minLength: 0)
                                control("Close \(tab.title)", "xmark") { browser.send("close", id: tab.id) }
                            }.padding(.leading, 12)
                            Button {
                                browser.send("select", id: tab.id)
                                overview = false
                            } label: {
                                Color(uiColor: .secondarySystemGroupedBackground)
                                    .frame(height: 180)
                                    .overlay(alignment: .top) {
                                        if let preview = browser.preview(tab) {
                                            Image(uiImage: preview).resizable().scaledToFill()
                                        } else {
                                            VStack(spacing: 12) {
                                                Image(systemName: "globe").font(.largeTitle)
                                                Text(tab.host).lineLimit(2).font(.footnote)
                                            }.padding().frame(maxHeight: .infinity)
                                        }
                                    }.clipped()
                            }.accessibilityLabel(tab.title)
                        }
                        .background(Color(uiColor: .tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tab.id == browser.selected ? Color.blue : Color.clear, lineWidth: 2))
                    }
                }.padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("\(browser.tabs.count) tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("New tab", action: newTab) }
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { overview = false } }
            }
        }
    }
}

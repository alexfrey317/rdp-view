import SwiftUI

struct RelayView: View {
    let active: Bool
    let options: () -> Void
    @StateObject private var browser = RelayBrowser()
    @State private var address = ""
    @State private var overview = false
    @State private var expandedGroups = Set<String>()
    @State private var editingTab: Int?
    private var editing: Bool { editingTab != nil && editingTab == browser.selected }
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(uiColor: .systemBackground)
                if let notice = browser.notice {
                    VStack(spacing: 16) {
                        Image(systemName: "globe").font(.system(size: 48)).foregroundStyle(.blue)
                        Text(notice).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Reconnect", action: browser.connect).buttonStyle(.bordered)
                    }.padding(32)
                } else if let failure = browser.failure {
                    VStack(spacing: 16) {
                        Text(failure).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        if browser.desktop {
                            Button("Refresh view", action: browser.connect).buttonStyle(.bordered)
                            Button("Browse on iPhone", action: browser.changeRenderer)
                        } else if browser.web != nil {
                            Button(browser.recoveryAction, action: browser.reload).buttonStyle(.bordered)
                        }
                    }.padding(32)
                } else if browser.desktop && browser.current?.url.isEmpty == false {
                    ForEach(browser.documents, id: \.id) { item in
                        let visible = item.id == browser.selected
                        DesktopView(browser: browser, item: item)
                            .opacity(visible ? 1 : 0)
                            .allowsHitTesting(visible && browser.readyForInput)
                            .accessibilityHidden(!visible)
                    }
                    if !browser.readyForInput {
                        ProgressView("Reading Windows Chrome…")
                            .opacity(browser.document == nil ? 1 : 0)
                            .task(id: browser.current?.key) {
                                try? await Task.sleep(nanoseconds: 10_000_000_000)
                                if !Task.isCancelled && !browser.readyForInput && !browser.switching {
                                    browser.failure = "Windows Chrome hasn’t sent this page. Try refreshing the view."
                                }
                            }
                    }
                } else if let web = browser.web {
                    RelayCanvas(web: web, options: options)
                        .id(ObjectIdentifier(web))
                        .allowsHitTesting(!browser.switching)
                        .clipped()
                } else if browser.current?.url.isEmpty == true {
                    VStack(spacing: 16) {
                        Image(systemName: "globe").font(.system(size: 52)).foregroundStyle(.blue)
                        Text(browser.current?.title ?? "New Tab").font(.title2.bold())
                        Text("Search or enter an address below.").foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView("Opening Chrome…")
                }
                if editing {
                    Color.black.opacity(0.2).onTapGesture { editingTab = nil }
                }
            }
            ProgressView(value: browser.progress)
                .opacity(browser.progress > 0 && browser.progress < 1 && browser.failure == nil ? 1 : 0)
                .frame(height: 2)
            VStack(spacing: 4) {
                addressBar.disabled(browser.openingTab)
                if !editing { toolbar.disabled(browser.switching) }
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
                                browser.go(address)
                            }
                            editingTab = nil
                        }
                    Button { address = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Clear address")
                } else {
                    Button {
                        address = browser.url?.absoluteString ?? ""
                        editingTab = browser.selected
                    } label: {
                        HStack {
                            Image(systemName: browser.url?.scheme == "http" ? "exclamationmark.triangle" :
                                (browser.desktop ? "desktopcomputer" : "globe"))
                            Text(browser.url?.host ?? "Search or enter address")
                                .lineLimit(1).frame(maxWidth: .infinity)
                        }.contentShape(Rectangle())
                    }.disabled(browser.switching)
                    control("Reload", "arrow.clockwise", action: browser.reload)
                }
            }
            .padding(.leading, 14).padding(.trailing, editing ? 14 : 0)
            .frame(height: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            .foregroundStyle(.primary)
            .simultaneousGesture(DragGesture(minimumDistance: 48).onEnded { swipe in
                guard !editing, abs(swipe.translation.width) > abs(swipe.translation.height) else { return }
                browser.swipe(by: swipe.translation.width < 0 ? 1 : -1)
            })
            if editing { Button("Cancel") { editingTab = nil } }
        }
    }

    private var toolbar: some View {
        HStack {
            control("Back", "chevron.left") { browser.history(back: true) }
            Spacer()
            control("Forward", "chevron.right") { browser.history(back: false) }
            Spacer()
            control("New tab", "plus", action: newTab)
                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            Spacer()
            Button {
                browser.snapshot()
                if let group = browser.current?.group { expandedGroups.insert(group) }
                overview = true
            } label: {
                Text("\(browser.tabs.count)").font(.caption.bold())
                    .frame(width: 24, height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(lineWidth: 2))
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("\(browser.tabs.count) tabs")
            Spacer()
            Menu {
                Button(action: newTab) { Label("New tab", systemImage: "plus") }
                if let current = browser.current {
                    if let url = browser.url {
                        ShareLink(item: url)
                    }
                    Button(role: .destructive) { browser.send("close", id: current.id) } label: {
                        Label("Close tab", systemImage: "xmark")
                    }
                }
                Button(action: options) { Label("Connection options", systemImage: "desktopcomputer") }
                Button(action: browser.changeRenderer) {
                    Label(browser.desktop ? "Browse on iPhone" : "Use Windows Chrome",
                          systemImage: browser.desktop ? "iphone" : "desktopcomputer")
                }
                Text(browser.desktop ? "Actions happen in Windows Chrome." : "Website sign-ins stay on this iPhone.")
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

    private func cards(_ tabs: [ChromeTab]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 14)], spacing: 16) {
            ForEach(tabs) { tab in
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
        }
    }

    private func groupCard(_ section: TabSection, group: String) -> some View {
        let expanded = expandedGroups.contains(group)
        return VStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if expanded { expandedGroups.remove(group) }
                    else { expandedGroups.insert(group) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.stack.fill").foregroundStyle(.blue)
                    Text(section.tabs[0].host).lineLimit(1).font(.headline)
                    Spacer()
                    Text("\(section.tabs.count)").monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.bold())
                }.frame(minHeight: 32).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded { cards(section.tabs) }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }

    private var tabGrid: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(TabSection.sections(browser.tabs)) { section in
                        if let group = section.group { groupCard(section, group: group) }
                        else { cards(section.tabs) }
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

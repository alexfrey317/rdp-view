import SwiftUI

@MainActor
final class RelayBrowser: ObservableObject {
    @Published var tabs = [ChromeTab]()
    @Published var selected: Int?
    @Published var created: Int?
    @Published var openingTab = false
    @Published var notice: String?
    @Published var waiting = true
    @Published var typing = false
    var current: ChromeTab? { tabs.first { $0.id == selected } }
    weak var screen: RelayScreen?
    private var connection: RelayConnection?
    private let previews = NSCache<NSNumber, UIImage>()

    func connect() {
        disconnect()
        notice = nil
        guard let link = RelayConnection(descriptor: rdpview_relay_open()) else {
            notice = "Waiting for the workstation."
            return
        }
        connection = link
        resize()
        Task.detached(priority: .userInitiated) { [weak self] in
            while let message = try? link.receive() {
                let image = message.data.flatMap { UIImage(data: $0)?.preparingForDisplay() }
                await self?.receive(message, image: image, from: link)
            }
            await self?.ended(link)
        }
    }

    func disconnect() {
        connection?.stop()
        connection = nil
        screen?.resignFirstResponder()
        screen?.image = nil
        waiting = true
        tabs = []
        selected = nil
        created = nil
        openingTab = false
        previews.removeAllObjects()
    }

    private func ended(_ link: RelayConnection) {
        guard connection === link else { return }
        disconnect()
        notice = "Open Chrome on Windows and check that RDPView Relay is enabled."
    }

    func resize() {
        guard let size = screen?.bounds.size, size.width > 0, size.height > 0 else { return }
        connection?.send(["type": "size", "width": Int(size.width), "height": Int(size.height)])
    }

    func send(_ type: String, id: Int? = nil, text: String? = nil, points: [[String: CGFloat]]? = nil) {
        if type == "new" {
            guard connection != nil, !openingTab else { return }
            openingTab = true
        }
        var message: [String: Any] = ["type": type]
        message["id"] = id ?? selected
        message["text"] = text
        message["points"] = points
        connection?.send(message)
    }

    func preview(_ tab: ChromeTab) -> UIImage? {
        tab.id == selected ? screen?.image : previews.object(forKey: NSNumber(value: tab.id))
    }

    private func receive(_ message: RelayMessage, image: UIImage?, from link: RelayConnection) {
        guard connection === link else { return }
        switch message.type {
        case "tabs":
            if selected != message.id || message.tabs?.first(where: { $0.id == selected })?.url.isEmpty == true {
                if let id = selected, let thumbnail = screen?.image?.preparingThumbnail(of: CGSize(width: 360, height: 640)) {
                    previews.countLimit = 12
                    previews.setObject(thumbnail, forKey: NSNumber(value: id))
                }
                screen?.resignFirstResponder()
                screen?.image = nil
                waiting = true
                notice = nil
                selected = message.id
            }
            tabs = message.tabs ?? []
        case "created":
            openingTab = false
            if message.id == selected { created = message.id }
        case "frame":
            if let seq = message.seq { link.send(["type": "ack", "seq": seq]) }
            guard message.id == selected, let image else { return }
            screen?.image = image
            if waiting { waiting = false }
            if notice != nil { notice = nil }
        case "keyboard" where message.id == selected:
            if message.visible == true { screen?.becomeFirstResponder() }
            else { screen?.resignFirstResponder() }
        case "error":
            openingTab = false
            screen?.resignFirstResponder()
            screen?.image = nil
            notice = message.message
        default: break
        }
    }
}

struct RelayCanvas: UIViewRepresentable {
    let browser: RelayBrowser
    let options: () -> Void

    func makeUIView(context: Context) -> RelayScreen {
        let screen = RelayScreen()
        screen.browser = browser
        browser.screen = screen
        screen.isUserInteractionEnabled = true
        screen.isMultipleTouchEnabled = true
        screen.options = options
        let tap = UITapGestureRecognizer(target: screen, action: #selector(RelayScreen.showOptions))
        tap.numberOfTouchesRequired = 2
        screen.addGestureRecognizer(tap)
        return screen
    }

    func updateUIView(_ view: RelayScreen, context: Context) {}
}

final class RelayScreen: UIImageView, UIKeyInput {
    weak var browser: RelayBrowser?
    var options: (() -> Void)?
    private var viewport = CGSize.zero
    private var touches = [UITouch]()

    override func layoutSubviews() {
        super.layoutSubviews()
        if viewport != bounds.size {
            viewport = bounds.size
            browser?.resize()
        }
    }

    @objc func showOptions() { options?() }
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }
    override var canBecomeFirstResponder: Bool { true }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        browser?.typing = isFirstResponder
        return result
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        browser?.typing = isFirstResponder
        return result
    }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no

    func insertText(_ text: String) {
        if text == "\n" { browser?.send("enter") }
        else { browser?.send("text", text: text) }
    }
    func deleteBackward() { browser?.send("delete") }

    private func send(_ type: String) {
        browser?.send(type, points: touches.map { touch in
            let p = touch.location(in: self)
            return ["x": p.x, "y": p.y]
        })
    }

    override func touchesBegan(_ set: Set<UITouch>, with event: UIEvent?) {
        touches.append(contentsOf: set)
        send("touchStart")
    }

    override func touchesMoved(_ set: Set<UITouch>, with event: UIEvent?) {
        send("touchMove")
    }

    override func touchesEnded(_ set: Set<UITouch>, with event: UIEvent?) {
        touches.removeAll { set.contains($0) }
        if touches.isEmpty { send("touchEnd") }
    }

    override func touchesCancelled(_ set: Set<UITouch>, with event: UIEvent?) {
        touches.removeAll()
        send("touchCancel")
    }
}
